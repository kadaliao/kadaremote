#if os(macOS)
import Foundation
import KadaCore

/// Serves one connection for mapped ports: tells which ports there are and connects to them.
@MainActor
final class PortChannel {
    let link: ControlLink
    private let tunnels: Tunnels
    private var watcher: Task<Void, Never>?

    /// `own` is the port of this host itself, which must not be reached from inside.
    init(link: ControlLink, own: Int) {
        self.link = link
        tunnels = Tunnels(link: link) { port in port == own ? nil : Loopback.connect(to: port) }
    }

    func run() async {
        try? await tunnels.run { _ in }
        watcher?.cancel()
    }

    func close() {
        watcher?.cancel()
        link.close()
    }

    /// The connection stays while ports are not allowed, so that it goes on once they are.
    func allow(_ allowed: Bool, because why: String) {
        watcher?.cancel()
        watcher = nil
        tunnels.setOpen(allowed)
        guard allowed else { return link.send(.portsOff(why)) }
        watcher = Task { [link] in
            var told: [ListeningPort]?
            while !Task.isCancelled {
                let now = await Self.scan()
                guard !Task.isCancelled else { return }
                if now != told { told = now; link.send(.ports(now)) }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private nonisolated static func scan() async -> [ListeningPort] { PortScanner.listening() }
}
#endif
