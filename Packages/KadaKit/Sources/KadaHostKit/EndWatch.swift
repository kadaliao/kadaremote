#if os(macOS)
import Foundation

/// Finds out, from outside, that this app has ended without saying so.
///
/// A second process of the same program waits at the end of a pipe. However the app ends,
/// the system closes the pipe.
final class EndWatch {
    private enum Word { static let act = UInt8(ascii: "L"), leave = UInt8(ascii: "N") }

    private let process = Process()
    private let pipe = Pipe()
    private var out: Int32 { pipe.fileHandleForWriting.fileDescriptor }

    /// Whether the other process has something to do should the app end now.
    var acts: Bool { didSet { if acts != oldValue { tell() } } }

    init?(_ arguments: [String], acts: Bool) {
        self.acts = acts
        guard let program = Bundle.main.executableURL else { return nil }
        process.executableURL = program
        process.arguments = arguments
        process.standardInput = pipe
        // Another child holding this end would keep the pipe open, and a dead watcher must not end the app.
        _ = fcntl(out, F_SETFD, FD_CLOEXEC)
        _ = fcntl(out, F_SETNOSIGPIPE, 1)
        do { try process.run() } catch { return nil }
        tell()
    }

    /// Nothing to watch any more: the other process ends too.
    func dismiss() {
        acts = false
        try? pipe.fileHandleForWriting.close()
    }

    private func tell() {
        var word = acts ? Word.act : Word.leave
        _ = write(out, &word, 1)
    }

    // MARK: In the other process

    /// Outlives whatever ends the app, such as ⌃C in a terminal.
    static func detach() {
        setsid()
        for s in [SIGINT, SIGHUP, SIGPIPE] { signal(s, SIG_IGN) }
    }

    /// Reads until the app is gone. True if its last word was to act.
    static func waitForEnd(of file: Int32 = STDIN_FILENO) -> Bool {
        var word = Word.leave, next: UInt8 = 0
        while true {
            let n = read(file, &next, 1)
            if n == 1 { word = next } else if n == 0 || errno != EINTR { return word == Word.act }
        }
    }
}
#endif
