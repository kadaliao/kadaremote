#if os(macOS)
import CoreGraphics
import Foundation

/// Locks the computer if this app dies while the privacy covers are up: they vanish with
/// it, and nobody else would.
///
/// A second process of the same program waits at the end of a pipe. However the app ends,
/// the system closes the pipe.
public final class LockGuard {
    private static let flag = "--lock-guard"
    private enum Word { static let lock = UInt8(ascii: "L"), leave = UInt8(ascii: "N") }

    private let process = Process()
    private let pipe = Pipe()
    private var out: Int32 { pipe.fileHandleForWriting.fileDescriptor }

    /// Whether to lock should the app die now.
    var locks: Bool { didSet { if locks != oldValue { tell() } } }

    /// With `rehearsal` the guard writes to that file instead of locking.
    init?(locks: Bool, rehearsal: String? = nil) {
        self.locks = locks
        guard let program = Bundle.main.executableURL else { return nil }
        process.executableURL = program
        process.arguments = [Self.flag] + (rehearsal.map { [$0] } ?? [])
        process.standardInput = pipe
        // Another child holding this end would keep the pipe open, and a dead guard must not end the app.
        _ = fcntl(out, F_SETFD, FD_CLOEXEC)
        _ = fcntl(out, F_SETNOSIGPIPE, 1)
        do { try process.run() } catch { return nil }
        tell()
    }

    /// The covers came down as they should.
    func dismiss() {
        locks = false
        try? pipe.fileHandleForWriting.close()
    }

    private func tell() {
        var word = locks ? Word.lock : Word.leave
        _ = write(out, &word, 1)
    }

    // MARK: In the guard's own process

    /// Call first thing in `main`. Doesn't return in the guard's process.
    public static func runIfAsked() {
        let arguments = CommandLine.arguments
        guard arguments.count > 1, arguments[1] == flag else { return }
        // Outlive whatever ends the app, such as ⌃C in a terminal.
        setsid()
        for s in [SIGINT, SIGHUP, SIGPIPE] { signal(s, SIG_IGN) }
        if waitForEnd(of: STDIN_FILENO) {
            if arguments.count > 2 { try? Data("lock\n".utf8).write(to: URL(fileURLWithPath: arguments[2])) } else { lock() }
        }
        exit(0)
    }

    /// Reads until the other side is gone. True if its last word was to lock.
    static func waitForEnd(of file: Int32) -> Bool {
        var word = Word.leave, next: UInt8 = 0
        while true {
            let n = read(file, &next, 1)
            if n == 1 { word = next } else if n == 0 || errno != EINTR { return word == Word.lock }
        }
    }

    private static func lock() {
        for _ in 0..<5 where !isLocked {
            lockScreen()
            for _ in 0..<10 where !isLocked { usleep(100_000) }
        }
    }

    /// Asks the login window to lock right away.
    static func lockScreen() {
        typealias Lock = @convention(c) () -> Int32
        let login = dlopen("/System/Library/PrivateFrameworks/login.framework/login", RTLD_NOW)
        if let f = login.flatMap({ dlsym($0, "SACLockScreenImmediate") }) { _ = unsafeBitCast(f, to: Lock.self)() }
    }

    static var isLocked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }
}
#endif
