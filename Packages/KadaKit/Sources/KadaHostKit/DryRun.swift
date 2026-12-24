#if os(macOS)
import Foundation
import OSLog

private let logger = Logger(subsystem: "com.kadaliao.kadaremote", category: "host")

/// Milestones of a session, for the system log and for `kadactl`.
func trace(_ text: @autoclosure () -> String) {
    let text = text()
    logger.notice("\(text, privacy: .public)")
    DryRun.trace?(text)
}

/// When set, what a viewer asks for is reported here instead of being done to
/// this Mac. Screen, sound and files keep working. Used by `kadactl host --dry-run`.
public enum DryRun {
    nonisolated(unsafe) public static var log: (@Sendable (String) -> Void)?
    /// Receives a copy of the host's log lines.
    nonisolated(unsafe) public static var trace: (@Sendable (String) -> Void)?

    /// Opens terminals in place of the user's own password. They run a plain shell.
    public static let password = "dry-run"

    static func skip(_ what: @autoclosure () -> String) -> Bool {
        guard let log else { return false }
        log(what())
        return true
    }
}
#endif
