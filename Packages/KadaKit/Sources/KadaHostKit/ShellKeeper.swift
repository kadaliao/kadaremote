#if os(macOS)
import CPty
import Foundation

/// Keeps one shell in a process of its own, so that it survives this app: quitting it, a new
/// version, a crash. The app finds the keepers again when it starts, see `KeptShell.find`.
///
/// A second process of the same program. The two talk over a socket; the first connection is
/// the keeper's standard input, later ones come in through a file only this user can reach.
public enum ShellKeeper {
    static let flag = "--shell-keeper"
    /// What to start. Tests have no program of their own that knows the flag.
    nonisolated(unsafe) static var program = Bundle.main.executableURL

    /// Call first thing in `main`. Doesn't return in the keeper's process.
    public static func runIfAsked() {
        let arguments = CommandLine.arguments
        guard arguments.count > 1, arguments[1] == flag else { return }
        // The shell must not get hold of it.
        let app = fcntl(STDIN_FILENO, F_DUPFD_CLOEXEC, 3)
        guard app >= 0 else { exit(1) }
        let null = open("/dev/null", O_RDWR)
        dup2(null, STDIN_FILENO)
        close(null)
        chdir("/")
        let keeper = Keeper(app)
        withExtendedLifetime(keeper) { dispatchMain() }
    }
}

/// What the app and a keeper tell each other. A keeper may be older than the app that finds
/// it, or newer: kinds are only ever added, and unknown ones ignored.
enum KeeperWord: UInt8 {
    // From the app.
    case start = 1, attach, detach, input, resize, seen, memo, end
    // From the keeper.
    case hello = 101, failed, opened, output, exited

    struct Start: Codable {
        var id: String
        /// Where to wait for the next app. Without it the shell ends with this one.
        var path: String?
        var columns: Int
        var rows: Int
        /// Not the user's own shell, for dry runs.
        var plain: Bool
        /// An idle shell nobody has come back to for this long is ended.
        var lifetime: TimeInterval
        var memo: Data
    }
    struct Hello: Codable {
        var id: String
        /// Whatever the app wanted to be told again.
        var memo: Data
    }
    struct View: Codable { var position = 0, columns = 80, rows = 24 }
    struct Opened: Codable { var position: Int, end: Int }
}

/// One end of the connection between the app and a keeper.
final class KeeperSocket: @unchecked Sendable {
    private let file: Int32
    private let reader: any DispatchSourceRead
    private let writing = DispatchQueue(label: "kada.keeper.write", qos: .userInteractive)
    private var buffer = Data()
    private static let longest = 64 << 20

    /// Both handlers run on `queue`; `closed` once, when the other end is gone or after `close`.
    init(_ file: Int32, queue: DispatchQueue, received: @escaping (KeeperSocket, KeeperWord, Data) -> Void, closed: @escaping (KeeperSocket) -> Void) {
        self.file = file
        // Writing to an end that is gone must not end this process. Not by ignoring the signal: shells would inherit that.
        var on: Int32 = 1
        setsockopt(file, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        reader = DispatchSource.makeReadSource(fileDescriptor: file, queue: queue)
        reader.setEventHandler { [weak self] in if let self { read(received) } }
        // Holds on to the socket until it is closed.
        reader.setCancelHandler { [self] in
            closed(self)
            writing.async { Darwin.close(file) }
            reader.setEventHandler {}
            reader.setCancelHandler {}
        }
    }

    func activate() { reader.activate() }

    func send(_ word: KeeperWord, _ body: Data = Data()) {
        let frame = Self.header(word, body.count) + body
        writing.async { [self] in
            var rest = frame[...]
            while !rest.isEmpty {
                let n = rest.withUnsafeBytes { Darwin.write(file, $0.baseAddress, $0.count) }
                if n > 0 { rest = rest.dropFirst(n) } else if errno != EINTR { return }
            }
        }
    }

    func send(_ word: KeeperWord, _ body: some Encodable) { send(word, (try? JSONEncoder().encode(body)) ?? Data()) }

    /// Waits until everything has been handed over, but not for ever.
    func flush() {
        let done = DispatchSemaphore(value: 0)
        writing.async { done.signal() }
        _ = done.wait(timeout: .now() + 2)
    }

    func close() {
        guard !reader.isCancelled else { return }
        reader.cancel()
        // The other end's writes fail from now on, instead of waiting. What is still to be sent from here goes out.
        shutdown(file, SHUT_RD)
    }

    private func read(_ received: (KeeperSocket, KeeperWord, Data) -> Void) {
        var chunk = [UInt8](repeating: 0, count: 128 << 10)
        let n = recv(file, &chunk, chunk.count, MSG_DONTWAIT)
        guard n > 0 else {
            if n == 0 || errno != EAGAIN && errno != EINTR { close() }
            return
        }
        buffer.append(contentsOf: chunk[..<n])
        while let (kind, length) = Self.parse(buffer) {
            guard length <= Self.longest else { return close() }
            guard buffer.count >= Self.headerSize + length else { break }
            let body = Data(buffer.dropFirst(Self.headerSize).prefix(length))
            buffer = Data(buffer.dropFirst(Self.headerSize + length))
            if let word = KeeperWord(rawValue: kind) { received(self, word, body) }
            if reader.isCancelled { return }
        }
    }

    // MARK: Frames: the kind, the length in four bytes, the body.

    private static let headerSize = 5

    private static func header(_ word: KeeperWord, _ length: Int) -> Data {
        Data([word.rawValue] + withUnsafeBytes(of: UInt32(length).bigEndian, Array.init))
    }

    private static func parse(_ data: Data) -> (kind: UInt8, length: Int)? {
        guard data.count >= headerSize else { return nil }
        let head = [UInt8](data.prefix(headerSize))
        return (head[0], head[1...].reduce(0) { $0 << 8 | Int($1) })
    }

    /// Reads a single frame, waiting for it no longer than a second.
    static func first(from file: Int32) -> (KeeperWord, Data)? {
        var limit = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(file, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        func take(_ count: Int) -> Data? {
            var bytes = [UInt8](repeating: 0, count: count), have = 0
            while have < count {
                let n = bytes.withUnsafeMutableBytes { recv(file, $0.baseAddress! + have, count - have, 0) }
                guard n > 0 else { return nil }
                have += n
            }
            return Data(bytes)
        }
        guard let head = take(headerSize), let (kind, length) = parse(head), length <= 1 << 20, let word = KeeperWord(rawValue: kind),
              let body = length == 0 ? Data() : take(length) else { return nil }
        return (word, body)
    }

    // MARK: Files

    /// `body` gets the address of the socket file at `path`.
    static func withAddress<T>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let fits = withUnsafeMutableBytes(of: &address.sun_path) { space in
            guard path.utf8.count < space.count else { return false }
            space.copyBytes(from: path.utf8)
            return true
        }
        guard fits else { return nil }
        return withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    }

    static func make() -> Int32 {
        let file = socket(AF_UNIX, SOCK_STREAM, 0)
        if file >= 0 { _ = fcntl(file, F_SETFD, FD_CLOEXEC) }
        return file
    }
}

extension KeeperSocket: ShellViewer {
    func opened(position: Int, end: Int) { send(.opened, KeeperWord.Opened(position: position, end: end)) }
    func output(_ data: Data) { send(.output, data) }
}

/// The keeper's side.
private final class Keeper: @unchecked Sendable {
    private let queue = DispatchQueue(label: "kada.keeper", qos: .userInteractive)
    private var app: KeeperSocket?
    private var shell: TerminalShell?
    private var start: KeeperWord.Start?
    private var memo = Data()
    private var entrance: (any DispatchSourceRead)?
    private var clock: (any DispatchSourceTimer)?

    init(_ file: Int32) { queue.sync { serve(file) } }

    private func serve(_ file: Int32) {
        // A newer app takes over from an older one.
        if let app { shell?.detach(app); app.close() }
        let socket = KeeperSocket(file, queue: queue) { [unowned self] in handle($1, $2, from: $0) } closed: { [unowned self] in left($0) }
        app = socket
        if let start { socket.send(.hello, KeeperWord.Hello(id: start.id, memo: memo)) }
        socket.activate()
    }

    private func left(_ socket: KeeperSocket) {
        shell?.detach(socket)
        guard app === socket else { return }
        app = nil
        guard start?.path == nil else { return }
        // Nobody could find it again.
        if let shell { shell.terminate() } else { exit(0) }
    }

    private func handle(_ word: KeeperWord, _ body: Data, from socket: KeeperSocket) {
        guard app === socket else { return }
        func decoded<T: Decodable>(_ type: T.Type) -> T? { try? JSONDecoder().decode(type, from: body) }
        switch word {
        case .start: if let s = decoded(KeeperWord.Start.self), start == nil { begin(s) }
        case .attach: if let v = decoded(KeeperWord.View.self) { shell?.attach(socket, position: v.position, columns: v.columns, rows: v.rows) }
        case .detach: shell?.detach(socket)
        case .input: shell?.type(body)
        case .resize: if let v = decoded(KeeperWord.View.self) { shell?.resize(columns: v.columns, rows: v.rows) }
        case .seen: if let v = decoded(KeeperWord.View.self) { shell?.seen(v.position) }
        case .memo: memo = body
        case .end: shell?.terminate()
        case .hello, .failed, .opened, .output, .exited: break
        }
    }

    private func begin(_ start: KeeperWord.Start) {
        do {
            if let path = start.path { try listen(at: path) }
            self.start = start
            memo = start.memo
            shell = try TerminalShell(program: start.plain ? .plain : .login, columns: start.columns, rows: start.rows) { [self] in queue.async { self.finish() } }
        } catch {
            app?.send(.failed, Data(error.localizedDescription.utf8))
            return finish()
        }
        let clock = DispatchSource.makeTimerSource(queue: queue), every = min(600, max(0.1, start.lifetime / 5))
        clock.schedule(deadline: .now() + every, repeating: every, leeway: .milliseconds(Int(every * 100)))
        clock.setEventHandler { [unowned self] in if let shell, shell.idle > start.lifetime { shell.terminate() } }
        clock.activate()
        self.clock = clock
    }

    private func listen(at path: String) throws {
        let file = KeeperSocket.make()
        unlink(path)
        guard file >= 0, KeeperSocket.withAddress(path, { bind(file, $0, $1) }) == 0, chmod(path, 0o600) == 0, Darwin.listen(file, 4) == 0 else {
            throw HostError("终端打不开：\(String(cString: strerror(errno)))")
        }
        let entrance = DispatchSource.makeReadSource(fileDescriptor: file, queue: queue)
        entrance.setEventHandler { [unowned self] in
            let next = accept(file, nil, nil)
            guard next >= 0 else { return }
            var user = uid_t.max, group = gid_t.max
            guard getpeereid(next, &user, &group) == 0, user == getuid() else { close(next); return }
            _ = fcntl(next, F_SETFD, FD_CLOEXEC)
            serve(next)
        }
        entrance.activate()
        self.entrance = entrance
    }

    /// The shell is gone, and with it the reason for this process.
    private func finish() {
        if let path = start?.path { unlink(path) }
        if shell != nil { app?.send(.exited) }
        app?.flush()
        exit(0)
    }
}
#endif
