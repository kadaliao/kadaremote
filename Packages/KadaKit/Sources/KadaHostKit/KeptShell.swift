#if os(macOS)
import CPty
import CryptoKit
import Foundation
import KadaCore

/// The app's side of a shell that a `ShellKeeper` holds: passes on what the shell and the
/// device that looks at it have to say.
final class KeptShell: @unchecked Sendable {
    /// Left with the keeper, for the next time this app starts.
    struct Memo: Codable, Equatable {
        /// Key of the device it was opened from; no other gets to see it.
        var owner: Data
        var name: String
        var since: Date
        /// What gets that device back in without the password, hashed.
        var pass: Data?
    }

    private struct Viewer {
        let link: ControlLink
        let pass: Data
    }

    let id: String
    private let queue = DispatchQueue(label: "kada.terminal", qos: .userInteractive)
    private let ended: @Sendable (_ id: String) -> Void
    private var socket: KeeperSocket!
    private var kept: Memo
    private var viewer: Viewer?
    /// Attached, but the keeper has not answered yet: until then its output is for the last viewer.
    private var awaited = 0
    private var ending = false
    private var over = false

    private static let overText = "终端已经结束"

    private init(id: String, memo: Memo, file: Int32, ended: @escaping @Sendable (_ id: String) -> Void) {
        self.id = id
        self.ended = ended
        kept = memo
        socket = KeeperSocket(file, queue: queue) { [weak self] in self?.handle($1, $2) } closed: { [weak self] _ in self?.lost() }
    }

    // MARK: Starting and finding

    /// `ended` runs once the shell is gone, on no particular thread. With a `folder` the shell
    /// survives this app and can be found there.
    static func start(memo: Memo, columns: Int, rows: Int, plain: Bool, folder: URL?, lifetime: TimeInterval,
                      ended: @escaping @Sendable (_ id: String) -> Void) throws -> KeptShell {
        guard let program = ShellKeeper.program else { throw HostError("终端打不开：找不到自己的程序") }
        let id = UUID().uuidString
        var ends: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else { throw HostError("终端打不开：\(String(cString: strerror(errno)))") }
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        let arguments = [strdup(program.path), strdup(ShellKeeper.flag), nil]
        defer { for a in arguments { free(a) } }
        let process = KDSpawnApart(program.path, arguments, environ, ends[1])
        let why = errno
        close(ends[1])
        guard process > 0 else {
            close(ends[0])
            throw HostError("终端打不开：\(String(cString: strerror(why)))")
        }
        // Only so that it doesn't stay around as a zombie.
        let watch = DispatchSource.makeProcessSource(identifier: process, eventMask: .exit, queue: .global(qos: .utility))
        watch.setEventHandler {
            var status: Int32 = 0
            waitpid(process, &status, 0)
            watch.cancel()
            watch.setEventHandler {}
        }
        watch.activate()
        let shell = KeptShell(id: id, memo: memo, file: ends[0], ended: ended)
        shell.socket.send(.start, KeeperWord.Start(id: id, path: folder.map { $0.appending(path: String(id.prefix(8))).path(percentEncoded: false) },
                                                   columns: columns, rows: rows, plain: plain, lifetime: lifetime, memo: shell.encoded))
        shell.socket.activate()
        return shell
    }

    /// The shells that an earlier run of this app left in `folder`.
    static func find(in folder: URL, except known: Set<String>, ended: @escaping @Sendable (_ id: String) -> Void) -> [KeptShell] {
        let known = Set(known.map { $0.prefix(8) })
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []).compactMap { name in
            guard !known.contains(name[...]) else { return nil }
            let path = folder.appending(path: name).path(percentEncoded: false), file = KeeperSocket.make()
            guard file >= 0 else { return nil }
            guard KeeperSocket.withAddress(path, { connect(file, $0, $1) }) == 0 else {
                // Left over from before the computer was started.
                if errno == ECONNREFUSED { unlink(path) }
                close(file)
                return nil
            }
            guard case (.hello, let body)? = KeeperSocket.first(from: file), let hello = try? JSONDecoder().decode(KeeperWord.Hello.self, from: body),
                  let memo = try? JSONDecoder().decode(Memo.self, from: hello.memo) else {
                close(file)
                return nil
            }
            let shell = KeptShell(id: hello.id, memo: memo, file: file, ended: ended)
            shell.socket.activate()
            return shell
        }
    }

    /// Where the shells of a host that keeps its data in `directory` are found. Short, as the
    /// path of a socket may have 103 bytes, and for nobody else to enter.
    static func folder(for directory: URL) throws -> URL {
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        let base = confstr(_CS_DARWIN_USER_DIR, &path, path.count) > 0 ? URL(fileURLWithFileSystemRepresentation: path, isDirectory: true, relativeTo: nil) : FileManager.default.temporaryDirectory
        let name = SHA256.hash(data: Data(directory.standardizedFileURL.path(percentEncoded: false).utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        let folder = base.appending(path: "com.kadaliao.kadaremote/\(name)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return folder
    }

    // MARK: Use

    var memo: Memo { queue.sync { kept } }
    var isEnding: Bool { queue.sync { ending || over } }

    func setPass(_ hash: Data) {
        queue.async { [self] in
            kept.pass = hash
            socket.send(.memo, encoded)
        }
    }

    /// Shows the shell over `link` from now on. `position` is how far the viewer already got.
    func attach(_ link: ControlLink, pass: Data, position: Int, columns: Int, rows: Int) {
        queue.async { [self] in
            guard !over else { return link.send(.terminalClosed(.init(.exited, Self.overText))) }
            if let old = viewer, old.link !== link { old.link.close() }
            viewer = Viewer(link: link, pass: pass)
            awaited += 1
            socket.send(.attach, KeeperWord.View(position: position, columns: columns, rows: rows))
        }
    }

    func detach(_ link: ControlLink) {
        queue.async { [self] in
            guard viewer?.link === link else { return }
            viewer = nil
            socket.send(.detach)
        }
    }

    /// The viewer has shown everything before `position`.
    func seen(_ position: Int, by link: ControlLink) { pass(link) { $0.send(.seen, KeeperWord.View(position: position)) } }
    func type(_ data: Data, from link: ControlLink) { pass(link) { $0.send(.input, data) } }
    func resize(columns: Int, rows: Int, by link: ControlLink) { pass(link) { $0.send(.resize, KeeperWord.View(columns: columns, rows: rows)) } }

    /// Ends the shell and what runs in it, telling the viewer `why`.
    func terminate(because why: String? = nil) {
        queue.async { [self] in
            guard !over else { return }
            ending = true
            if let why {
                viewer?.link.send(.terminalClosed(.init(.refused, why)))
                viewer = nil
            }
            socket.send(.end)
        }
    }

    /// Lets go of the shell without ending it, as when this app quits.
    func leave() { queue.async { [self] in socket.close() } }

    // MARK: Inside

    private var encoded: Data { (try? JSONEncoder().encode(kept)) ?? Data() }

    private func pass(_ link: ControlLink, _ body: @escaping @Sendable (KeeperSocket) -> Void) {
        queue.async { [self] in if viewer?.link === link { body(socket) } }
    }

    private func handle(_ word: KeeperWord, _ body: Data) {
        switch word {
        case .opened:
            guard let opened = try? JSONDecoder().decode(KeeperWord.Opened.self, from: body) else { return }
            awaited -= 1
            if awaited == 0, let viewer { viewer.link.send(.terminalOpened(TerminalOpened(id: id, position: opened.position, end: opened.end, pass: viewer.pass))) }
        case .output: if awaited == 0 { viewer?.link.send(.terminalOutput, attachment: body) }
        case .exited: finish(.init(.exited, Self.overText))
        case .failed: finish(.init(.refused, String(decoding: body, as: UTF8.self)))
        default: break
        }
    }

    private func finish(_ closed: TerminalClosed) {
        viewer?.link.send(.terminalClosed(closed))
        viewer = nil
        socket.close()
    }

    /// The keeper is gone, or was let go of. A viewer that is still there connects again and gets a new shell.
    private func lost() {
        guard !over else { return }
        over = true
        viewer?.link.close()
        viewer = nil
        ended(id)
    }
}
#endif
