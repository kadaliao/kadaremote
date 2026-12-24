#if os(macOS)
import Foundation
import KadaCore

/// Serves one terminal connection.
actor TerminalChannel {
    enum Answer {
        case shell(KeptShell, pass: Data)
        case locked(String?)
    }

    private let link: ControlLink
    private let open: @Sendable (TerminalRequest) async throws -> Answer
    private var shell: KeptShell?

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
