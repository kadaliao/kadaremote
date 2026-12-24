#if os(macOS)
import CPty
import Foundation
import KadaCore

/// A shell on a pseudo terminal, for one device.
///
/// It belongs to the computer, not to the connection: a phone that is put away drops its
/// connection, but what was started goes on, and the phone gets the missed output when it
/// comes back.
final class TerminalShell: @unchecked Sendable {
    /// The connection that shows this shell now. Positions count bytes since the shell began.
    private struct Viewer {
        let link: ControlLink
        var sent: Int
        var seen: Int
    }

    let id = UUID().uuidString
    /// Key of the device it was opened from; no other gets to see it.
    let owner: Data
    let since = Date.now

    private let queue = DispatchQueue(label: "kada.terminal", qos: .userInteractive)
    private let file: Int32
    private let process: pid_t
    private let reader: any DispatchSourceRead
    private let watch: any DispatchSourceProcess
    private let ended: @Sendable (_ id: String) -> Void

    /// The latest output, `began` being the position of its first byte.
    private var output = Data()
    private var began = 0
    private var end: Int { began + output.count }
    private var viewer: Viewer?
    private var leftAt: Date?
    private var paused = false
    private var typed = Data()
    private var retrying = false
    /// Told to end, and then gone.
    private var ending = false
    private var over = false

    private static let overText = "终端已经结束"
    /// How much a viewer who comes back can still read.
    static let kept = 256 << 10
    /// Sent but not shown yet. Small enough that ⌃C during a flood works at once.
    static let window = 256 << 10
    static let chunk = 32 << 10
    /// Read but not sent yet, before the shell has to wait.
    private static let ahead = 64 << 10

    /// `ended` runs once the shell is gone, on no particular thread.
    init(owner: Data, program: Program = .login, columns: Int, rows: Int, ended: @escaping @Sendable (_ id: String) -> Void) throws {
        self.owner = owner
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

    /// Shows the shell over `link` from now on. `position` is how far the viewer already got.
    func attach(_ link: ControlLink, pass: Data, position: Int, columns: Int, rows: Int) {
        queue.async { [self] in
            guard !over else { return link.send(.terminalClosed(.init(.exited, Self.overText))) }
            if let old = viewer, old.link !== link { old.link.close() }
            let from = resume(at: position)
            viewer = Viewer(link: link, sent: from, seen: from)
            leftAt = nil
            link.send(.terminalOpened(TerminalOpened(id: id, position: from, end: end, pass: pass)))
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

    func detach(_ link: ControlLink) {
        queue.async { [self] in
            guard viewer?.link === link else { return }
            viewer = nil
            leftAt = .now
            pump()
        }
    }

    /// The viewer has shown everything before `position`.
    func seen(_ position: Int, by link: ControlLink) {
        queue.async { [self] in
            guard let v = viewer, v.link === link, position > v.seen, position <= v.sent else { return }
            viewer?.seen = position
            pump()
        }
    }

    func type(_ data: Data, from link: ControlLink) {
        queue.async { [self] in
            guard viewer?.link === link, typed.count < 16 << 20 else { return }
            typed.append(data)
            write()
        }
    }

    func resize(columns: Int, rows: Int, by link: ControlLink) {
        queue.async { [self] in if viewer?.link === link { setSize(columns, rows) } }
    }

    var isEnding: Bool { queue.sync { ending || over } }

    /// How long nobody has been looking; nil while someone is.
    var unattended: TimeInterval? { queue.sync { leftAt.map { Date.now.timeIntervalSince($0) } } }

    /// Ends the shell and what runs in it, telling the viewer `why`.
    func terminate(because why: String? = nil) {
        queue.async { [self] in
            guard !over else { return }
            ending = true
            if let why {
                viewer?.link.send(.terminalClosed(.init(.refused, why)))
                viewer = nil
                pump()
            }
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
            v.link.send(.terminalOutput, attachment: Data(part))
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
        viewer?.link.send(.terminalClosed(.init(.exited, Self.overText)))
        viewer = nil
        // A suspended source must be resumed before it can go.
        pauseReading(false)
        reader.cancel()
        watch.cancel()
        // The handler holds on to `self`.
        watch.setEventHandler {}
        ended(id)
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

/// Serves one terminal connection.
actor TerminalChannel {
    enum Answer {
        case shell(TerminalShell, pass: Data)
        case locked(String?)
    }

    private let link: ControlLink
    private let open: @Sendable (TerminalRequest) async throws -> Answer
    private var shell: TerminalShell?

    init(link: ControlLink, open: @escaping @Sendable (TerminalRequest) async throws -> Answer) {
        self.link = link
        self.open = open
    }

    func run() async {
        do { for try await (message, attachment) in link.messages { await handle(message, attachment) } } catch {}
        shell?.detach(link)
    }

    private func handle(_ message: ControlMessage, _ attachment: Data) async {
        switch message {
        case .terminalOpen(let request):
            do {
                switch try await open(request) {
                case .shell(let shell, let pass):
                    self.shell = shell
                    shell.attach(link, pass: pass, position: shell.id == request.id ? request.position : 0, columns: request.columns, rows: request.rows)
                case .locked(let why): link.send(.terminalLocked(why))
                }
            } catch { link.send(.terminalClosed(.init(.refused, error.localizedDescription))) }
        case .terminalInput: shell?.type(attachment, from: link)
        case .terminalSeen(let position): shell?.seen(position, by: link)
        case .terminalResize(let columns, let rows): shell?.resize(columns: columns, rows: rows, by: link)
        case .terminalEnd: shell?.terminate()
        case .ping(let n): link.send(.pong(n))
        default: break
        }
    }
}
#endif
