#if os(macOS)
import Darwin
import Foundation
import KadaCore

/// Finds the ports that the user's programs listen on. Takes a few milliseconds.
enum PortScanner {
    /// The system hands out ports from here on to programs that don't care which they get.
    static let firstRandom = 49152
    /// Leads into OrbStack's own machines; all others of its ports belong to containers.
    static let orbStackSSH = 32222

    /// Only what `localhost` leads to; other users' programs, the system's included, can't be seen.
    static func listening() -> [ListeningPort] {
        var found: [Int: ListeningPort] = [:]
        // The lowest process first, so that a server with several always goes by the same one.
        for pid in processes().sorted() where pid != getpid() {
            let ports = ports(of: pid).filter { found[$0] == nil }
            guard !ports.isEmpty, let path = path(of: pid) else { continue }
            let folder = folder(of: pid)
            for port in ports { found[port] = describe(port: port, path: path, folder: folder) }
        }
        return found.values.sorted { $0.port < $1.port }
    }

    static func describe(port: Int, path: String, folder: String?, home: String = NSHomeDirectory()) -> ListeningPort {
        let name = path.split(separator: "/").last.map(String.init) ?? path
        let folder = folder.flatMap { $0 == "/" ? nil : $0 }
        let shown = folder.map { $0 == home ? "~" : $0.hasPrefix(home + "/") ? "~" + $0.dropFirst(home.count) : $0 }
        return ListeningPort(port: port, program: name, folder: shown, usual: port < firstRandom && port != orbStackSSH && isUsual(path, name, folder, home))
    }

    /// Told by how a program was started: from a terminal it has the folder of a project,
    /// while what macOS starts by itself has none.
    private static func isUsual(_ path: String, _ name: String, _ folder: String?, _ home: String) -> Bool {
        if ["/System/", "/usr/libexec/", "/usr/sbin/"].contains(where: path.hasPrefix) { return false }
        // The ports of containers.
        if name == "com.docker.backend" || name == "OrbStack Helper" { return true }
        // Python is an app within a framework, wherever it comes from.
        if path.contains(".app/Contents/"), !path.hasSuffix("/Python.app/Contents/MacOS/Python"), !path.contains("/Xcode") { return false }
        // Android's tools talk to each other; a second set on the viewer would find the wrong ones.
        if path.contains("/platform-tools/") || path.contains("/emulator/") || name == "kadactl" { return false }
        guard let folder else { return false }
        return !folder.hasPrefix(home + "/Library/")
    }

    // MARK: Questions to the kernel

    private static func processes() -> [pid_t] {
        let size = Int32(MemoryLayout<pid_t>.stride)
        // Some room for those that start in between.
        var list = [pid_t](repeating: 0, count: Int(proc_listpids(UInt32(PROC_UID_ONLY), getuid(), nil, 0) / size) + 64)
        let count = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), &list, Int32(list.count) * size) / size
        return list.prefix(max(0, Int(count))).filter { $0 > 0 }
    }

    private static func ports(of pid: pid_t) -> Set<Int> {
        let size = Int32(MemoryLayout<proc_fdinfo>.stride)
        let room = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard room > 0 else { return [] }
        var files = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(room / size))
        let count = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &files, room) / size
        var ports: Set<Int> = []
        for file in files.prefix(max(0, Int(count))) where file.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            guard proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDSOCKETINFO, &info, Int32(MemoryLayout<socket_fdinfo>.size)) > 0,
                  info.psi.soi_kind == SOCKINFO_TCP, info.psi.soi_proto.pri_tcp.tcpsi_state == TSI_S_LISTEN else { continue }
            let socket = info.psi.soi_proto.pri_tcp.tcpsi_ini
            if isLocal(socket) { ports.insert(Int(UInt16(truncatingIfNeeded: socket.insi_lport).byteSwapped)) }
        }
        return ports
    }

    /// All addresses, or this Mac's own.
    private static func isLocal(_ socket: in_sockinfo) -> Bool {
        if socket.insi_vflag & UInt8(INI_IPV6) == 0 {
            let address = UInt32(bigEndian: socket.insi_laddr.ina_46.i46a_addr4.s_addr)
            return address == INADDR_ANY || address == INADDR_LOOPBACK
        }
        let bytes = withUnsafeBytes(of: socket.insi_laddr.ina_6) { Array($0) }
        return bytes.dropLast().allSatisfy { $0 == 0 } && bytes.last! <= 1
    }

    private static func path(of pid: pid_t) -> String? {
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let count = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        return count > 0 ? String(decoding: buffer.prefix(Int(count)), as: UTF8.self) : nil
    }

    private static func folder(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, Int32(MemoryLayout<proc_vnodepathinfo>.size)) > 0 else { return nil }
        let path = withUnsafeBytes(of: &info.pvi_cdir.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return path.isEmpty ? nil : path
    }
}
#endif
