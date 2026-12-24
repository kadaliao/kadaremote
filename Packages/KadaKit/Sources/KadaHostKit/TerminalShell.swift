#if os(macOS)
import CPty
import Foundation
import KadaCore

/// Where a shell's output goes.
protocol ShellViewer: AnyObject, Sendable {
    /// Output follows from `position` on; what is before `end` has been there already.
    func opened(position: Int, end: Int)
    func output(_ data: Data)
}

/// A shell on a pseudo terminal. Lives in a process of its own, see `ShellKeeper`.
///
/// It goes on without a viewer, and one that comes back gets the output it missed.
final class TerminalShell: @unchecked Sendable {
    /// Positions count bytes since the shell began.
    private struct Viewer {
        let to: any ShellViewer
        var sent: Int
        var seen: Int
    }

    private let queue = DispatchQueue(label: "kada.terminal", qos: .userInteractive)
    private let file: Int32
    private let process: pid_t
    private let reader: any DispatchSourceRead
    private let watch: any DispatchSourceProcess
    private let ended: @Sendable () -> Void

    /// The latest output, `began` being the position of its first byte.
    private var output = Data()
    private var began = 0
    private var end: Int { began + output.count }
    private var viewer: Viewer?
    /// Last seen with a viewer, a running command or new output.
    private var busyAt = Date.now
    private var paused = false
    private var typed = Data()
    private var retrying = false
    private var over = false

    /// How much a viewer who comes back can still read.
    static let kept = 256 << 10
    /// Sent but not shown yet. Small enough that ⌃C during a flood works at once.
    static let window = 256 << 10
    static let chunk = 32 << 10
    /// Read but not sent yet, before the shell has to wait.
    private static let ahead = 64 << 10

    /// `ended` runs once the shell is gone, on no particular thread.
    init(program: Program, columns: Int, rows: Int, ended: @escaping @Sendable () -> Void) throws {
        self.ended = ended
        var file: Int32 = -1
        let (columns, rows) = Self.allowed(columns, rows)
        let arguments = program.arguments.map { strdup($0) } + [nil], environment = program.environment.map { strdup("\($0)=\($1)") } + [nil]
        defer { for s in arguments + environment { free(s) } }
        process = KDSpawnOnTerminal(program.path, arguments, environment, program.directory, columns, rows, &file)
        guard process > 0 else { throw HostError("终端打不开：\(String(cString: strerror(errno)))") }
        self.file = file
        _ = fcntl(file, F_SETFL, fcntl(file, F_GETFL) | O_NONBLOCK)
        reader = DispatchSource.makeReadSource(fileDescriptor: file, queue: queue)
        watch = DispatchSource.makeProcessSource(identifier: process, eventMask: .exit, queue: queue)
        reader.setEventHandler { [weak self] in self?.read() }
        reader.setCancelHandler { close(file) }
        // Holds on to the shell until it has ended, so that nothing is left behind.
        watch.setEventHandler { self.exited() }
        reader.activate()
        watch.activate()
    }

    // MARK: Viewer

    /// Shows the shell to `to` from now on. `position` is how far the viewer already got.
    func attach(_ to: any ShellViewer, position: Int, columns: Int, rows: Int) {
        queue.async { [self] in
            guard !over else { return }
            let from = resume(at: position)
            viewer = Viewer(to: to, sent: from, seen: from)
            to.opened(position: from, end: end)
            // Part of the picture is lost: a change of size makes full-screen programs draw it again.
            if from > 0, from != position { setSize(columns, max(2, rows - 1)) }
            setSize(columns, rows)
            pump()
        }
    }

    /// Where to go on. If what follows `position` is gone, the first full line there still is.
    private func resume(at position: Int) -> Int {
        if (began...end).contains(position) { return position }
        return output.prefix(4096).firstIndex(of: 0x0A).map { began + $0 + 1 } ?? began
    }

    func detach(_ from: any ShellViewer) {
        queue.async { [self] in
            guard viewer?.to === from else { return }
            viewer = nil
            busyAt = .now
            pump()
        }
    }

    /// The viewer has shown everything before `position`.
    func seen(_ position: Int) {
        queue.async { [self] in
            guard let v = viewer, position > v.seen, position <= v.sent else { return }
            viewer?.seen = position
            pump()
        }
    }

    func type(_ data: Data) {
        queue.async { [self] in
            guard typed.count < 16 << 20 else { return }
            typed.append(data)
            write()
        }
    }

    func resize(columns: Int, rows: Int) { queue.async { [self] in setSize(columns, rows) } }

    /// How long nobody has been looking and nothing has been going on. Work that takes days,
    /// and its result afterwards, are not to be lost.
    var idle: TimeInterval {
        queue.sync {
            if viewer != nil || KDHasChildren(process) != 0 { busyAt = .now }
            return Date.now.timeIntervalSince(busyAt)
        }
    }

    /// Ends the shell and what runs in it.
    func terminate() {
        queue.async { [self] in
            guard !over else { return }
            kill(process, SIGHUP)
            kill(process, SIGCONT)
            queue.asyncAfter(deadline: .now() + 2) { [weak self] in
                if let self, !self.over { kill(self.process, SIGKILL) }
            }
        }
    }

    // MARK: Output

    private func read() {
        var buffer = [UInt8](repeating: 0, count: Self.chunk)
        // Reading less than there is lets other work on this queue have its turn.
        let n = Darwin.read(file, &buffer, buffer.count)
        guard n > 0 else {
            // Nobody has the terminal open any more; the process source does the rest.
            if n == 0 || errno != EAGAIN && errno != EINTR { pauseReading(true) }
            return
        }
        output.append(contentsOf: buffer[..<n])
        busyAt = .now
        pump()
        if output.count > Self.kept * 5 / 4 {
            // Never throws away what is still to be sent; `pump` keeps that small.
            let gone = min(output.count - Self.kept, (viewer?.sent ?? .max) - began)
            output = Data(output.dropFirst(gone))
            began += gone
        }
    }

    private func pump(everything: Bool = false) {
        while let v = viewer, v.sent < end, everything || v.sent - v.seen < Self.window {
            let from = v.sent - began, part = output[from..<min(from + Self.chunk, output.count)]
            v.to.output(Data(part))
            viewer?.sent += part.count
        }
        if !over { pauseReading(viewer.map { end - $0.sent >= Self.ahead } ?? false) }
    }

    private func pauseReading(_ pause: Bool) {
        guard pause != paused else { return }
        paused = pause
        pause ? reader.suspend() : reader.resume()
    }

    private func exited() {
        var status: Int32 = 0
        waitpid(process, &status, 0)
        over = true
        var buffer = [UInt8](repeating: 0, count: Self.chunk)
        // Its last words. Bounded, because something it left running may go on writing.
        for _ in 0..<64 {
            let n = Darwin.read(file, &buffer, buffer.count)
            guard n > 0 else { break }
            output.append(contentsOf: buffer[..<n])
        }
        pump(everything: true)
        viewer = nil
        // A suspended source must be resumed before it can go.
        pauseReading(false)
        reader.cancel()
        watch.cancel()
        // The handler holds on to `self`.
        watch.setEventHandler {}
        ended()
    }

    // MARK: Input

    private func write() {
        while !typed.isEmpty, !over {
            let n = typed.withUnsafeBytes { Darwin.write(file, $0.baseAddress, min($0.count, 4096)) }
            if n > 0 { typed = Data(typed.dropFirst(n)); continue }
            guard n < 0, errno == EAGAIN || errno == EINTR else { typed = Data(); return }
            // The program does not read as fast as something was pasted.
            guard !retrying else { return }
            retrying = true
            queue.asyncAfter(deadline: .now() + .milliseconds(3)) { [weak self] in
                self?.retrying = false
                self?.write()
            }
            return
        }
    }

    private func setSize(_ columns: Int, _ rows: Int) {
        let (columns, rows) = Self.allowed(columns, rows)
        var size = winsize(ws_row: rows, ws_col: columns, ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(file, TIOCSWINSZ, &size)
    }

    private static func allowed(_ columns: Int, _ rows: Int) -> (UInt16, UInt16) { (UInt16(min(max(columns, 2), 1000)), UInt16(min(max(rows, 2), 500))) }

    // MARK: What to run

    struct Program {
        var path: String
        var arguments: [String]
        var environment: [String: String]
        var directory: String

        /// The user's own shell, started the way Terminal does it. Nothing of this app's
        /// environment gets in, except for what belongs to the login session.
        static var login: Program {
            let user = getpwuid(getuid())?.pointee
            func text(_ p: UnsafeMutablePointer<CChar>?) -> String? { p.map { String(cString: $0) }.flatMap { $0.isEmpty ? nil : $0 } }
            var shell = text(user?.pw_shell) ?? "/bin/zsh"
            if access(shell, X_OK) != 0 { shell = "/bin/zsh" }
            return make(shell, home: text(user?.pw_dir) ?? NSHomeDirectory(), name: text(user?.pw_name) ?? NSUserName())
        }

        /// For dry runs: a real shell, but not the user's own set-up.
        static var plain: Program {
            var p = make("/bin/sh", home: NSTemporaryDirectory(), name: NSUserName())
            p.arguments = ["sh"]
            p.environment["PS1"] = "$ "
            p.environment["HISTFILE"] = "/dev/null"
            return p
        }

        private static func make(_ shell: String, home: String, name: String) -> Program {
            var environment = [
                "HOME": home, "USER": name, "LOGNAME": name, "SHELL": shell,
                "PATH": "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
                "TERM": "xterm-256color", "COLORTERM": "truecolor", "TERM_PROGRAM": "KadaRemote", "LANG": language,
            ]
            for key in ["SSH_AUTH_SOCK", "TMPDIR", "__CF_USER_TEXT_ENCODING"] { environment[key] = ProcessInfo.processInfo.environment[key] }
            // A dash in front of the name makes it a login shell.
            return Program(path: shell, arguments: ["-" + URL(fileURLWithPath: shell).lastPathComponent], environment: environment, directory: home)
        }

        private static var language: String {
            let l = Locale.current, name = "\(l.language.languageCode?.identifier ?? "en")_\(l.region?.identifier ?? "US").UTF-8"
            return FileManager.default.fileExists(atPath: "/usr/share/locale/" + name) ? name : "en_US.UTF-8"
        }
    }
}
#endif
