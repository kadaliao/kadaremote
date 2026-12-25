#if os(macOS)
import AppKit

/// Opens this app again after a crash. Nobody may be at the computer to do it, and until
/// then it can't be reached.
///
/// Only quitting counts as the end: a forced quit gets reopened as well, since that is what
/// one does to an app that hangs.
@MainActor
public final class ReopenGuard {
    private nonisolated static let flag = "--reopen-guard"
    private nonisolated static let mark = "-reopened"
    /// Or the system may ask whether to restore the windows, and wait for an answer.
    private nonisolated static let fresh = "-ApplePersistenceIgnoreState"

    private let watch: EndWatch
    private var quitting: (any NSObjectProtocol)?
    private var terminated: (any DispatchSourceSignal)?

    /// How many times in a row it has been reopened by now. 0 if somebody opened it.
    public nonisolated static let count = CommandLine.arguments.firstIndex(of: mark).flatMap { CommandLine.arguments[($0 + 1)...].first }.flatMap { Int($0) } ?? 0

    public var isOn: Bool { didSet { watch.acts = isOn } }

    public init?(isOn: Bool) {
        guard Bundle.main.bundleURL.pathExtension == "app",
              let watch = EndWatch([Self.flag, "\(Self.count)"] + Self.original(CommandLine.arguments.dropFirst()), acts: isOn) else { return nil }
        self.watch = watch
        self.isOn = isOn
        quitting = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.watch.dismiss() }
        }
        // `killall KadaRemote` means to quit too. Not by ignoring the signal: shells would inherit that.
        signal(SIGTERM) { _ in }
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { MainActor.assumeIsolated { NSApp.terminate(nil) } }
        source.resume()
        terminated = source
    }

    // MARK: In the guard's own process

    /// Call first thing in `main`. Doesn't return in the guard's process.
    public nonisolated static func runIfAsked() {
        let arguments = CommandLine.arguments
        guard arguments.count > 2, arguments[1] == flag, let before = Int(arguments[2]) else { return }
        let app = getppid(), started = ContinuousClock.now
        EndWatch.detach()
        guard EndWatch.waitForEnd() else { exit(0) }
        let times = started.duration(to: .now) > .seconds(600) ? 0 : max(0, before)
        guard times < pauses.count else { exit(1) }
        MainActor.assumeIsolated {
            // A run loop with nothing to wait for returns at once.
            Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in }
            let until = Date(timeIntervalSinceNow: pauses[times])
            repeat {
                RunLoop.main.run(until: min(until, Date(timeIntervalSinceNow: 1)))
                // Somebody was faster.
                if isRunning(besides: app) { exit(0) }
            } while Date() < until
            open(arguments[3...] + [mark, "\(times + 1)", fresh, "YES"])
        }
        exit(0)
    }

    /// An app that keeps crashing gets more and more time, and is left alone in the end.
    private nonisolated static let pauses: [TimeInterval] = [1, 5, 30, 120, 600, 1800]

    /// What the app was opened with, without what a guard added.
    nonisolated static func original(_ arguments: some Sequence<String>) -> [String] {
        var kept: [String] = [], skip = false
        for a in arguments {
            if skip { skip = false } else if a == mark || a == fresh { skip = true } else { kept.append(a) }
        }
        return kept
    }

    private static func isRunning(besides app: pid_t) -> Bool {
        let here = Bundle.main.bundleURL.resolvingSymlinksInPath()
        return NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "").contains {
            !$0.isTerminated && $0.processIdentifier != app && $0.bundleURL?.resolvingSymlinksInPath() == here
        }
    }

    private static func open(_ arguments: [String]) {
        let how = NSWorkspace.OpenConfiguration()
        how.activates = false
        how.addsToRecentItems = false
        // The system may still count the crashed one as running.
        how.createsNewApplicationInstance = true
        how.arguments = arguments
        nonisolated(unsafe) var done = false
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: how) { _, _ in DispatchQueue.main.async { done = true } }
        let limit = Date(timeIntervalSinceNow: 30)
        while !done, Date() < limit { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1)) }
    }
}
#endif
