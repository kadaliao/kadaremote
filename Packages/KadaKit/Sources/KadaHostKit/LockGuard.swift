#if os(macOS)
import CoreGraphics
import Foundation

/// Locks the computer if this app dies while the privacy covers are up: they vanish with
/// it, and nobody else would.
public final class LockGuard {
    private static let flag = "--lock-guard"
    private let watch: EndWatch

    /// Whether to lock should the app die now.
    var locks: Bool { didSet { watch.acts = locks } }

    /// With `rehearsal` the guard writes to that file instead of locking.
    init?(locks: Bool, rehearsal: String? = nil) {
        guard let watch = EndWatch([Self.flag] + (rehearsal.map { [$0] } ?? []), acts: locks) else { return nil }
        self.watch = watch
        self.locks = locks
    }

    /// The covers came down as they should.
    func dismiss() { watch.dismiss() }

    // MARK: In the guard's own process

    /// Call first thing in `main`. Doesn't return in the guard's process.
    public static func runIfAsked() {
        let arguments = CommandLine.arguments
        guard arguments.count > 1, arguments[1] == flag else { return }
        EndWatch.detach()
        if EndWatch.waitForEnd() {
            if arguments.count > 2 { try? Data("lock\n".utf8).write(to: URL(fileURLWithPath: arguments[2])) } else { lock() }
        }
        exit(0)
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
