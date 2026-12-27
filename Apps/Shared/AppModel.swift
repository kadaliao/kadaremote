import KadaClientKit
import KadaCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// What both apps share: this viewer's identity, its computers, and open sessions.
@MainActor
@Observable
final class AppModel {
    let store: DeviceStore
    let discovery = Discovery()
    let identity: DeviceIdentity
    let me: PeerDescription
    private(set) var sessions: [UUID: RemoteSession] = [:]
    /// Codes that came with a QR code, used once.
    private var codes: [UUID: String] = [:]
    /// The computer a link or QR code asked to open.
    var requested: UUID?
    var alert: String?
    #if os(macOS)
    /// Computers with an open desktop window, and whether each was opened just to watch.
    var desktops: Set<UUID> = []
    var watching: [UUID: Bool] = [:]
    /// Ports of other computers on this Mac. They stay mapped without any window.
    private(set) var mappers: [UUID: PortMapper] = [:]
    #endif

    init(directory: URL = .applicationSupportDirectory.appending(path: "KadaRemote", directoryHint: .isDirectory)) throws {
        store = DeviceStore(directory: directory)
        #if os(iOS)
        identity = try DeviceIdentity.loadOrCreate()
        #else
        identity = try DeviceIdentity.loadOrCreate(in: directory)
        #endif
        #if os(iOS)
        me = PeerDescription(name: UIDevice.current.name, model: UIDevice.current.model)
        #else
        me = PeerDescription(name: Host.current().localizedName ?? "Mac", model: "Mac")
        for d in store.devices where d.ports?.wantsAny == true { mapper(for: d.id).start() }
        #endif
    }

    #if os(macOS)
    @discardableResult
    func mapper(for id: UUID) -> PortMapper {
        if let m = mappers[id] { return m }
        let m = PortMapper(deviceID: id, store: store, identity: identity, me: me)
        mappers[id] = m
        return m
    }
    #endif

    func session(for id: UUID) -> RemoteSession? {
        if let s = sessions[id] { return s }
        guard let device = store.device(id) else { return nil }
        let s = RemoteSession(device: device, store: store, identity: identity, me: me, code: codes.removeValue(forKey: id))
        sessions[id] = s
        return s
    }

    func terminal(for id: UUID) -> RemoteTerminal { RemoteTerminal(deviceID: id, store: store, identity: identity, me: me) }

    /// Connects again if there is a session that has given up.
    func reopenSession(_ id: UUID) { sessions[id]?.open() }

    func closeSession(_ id: UUID) { sessions.removeValue(forKey: id)?.close() }

    func remove(_ id: UUID) {
        closeSession(id)
        #if os(macOS)
        mappers.removeValue(forKey: id)?.close()
        #endif
        store.remove(id)
    }

    @discardableResult
    func open(_ url: URL) -> Bool {
        guard let link = PairingLink(url: url) else { return false }
        let device = store.add(SavedDevice(fingerprint: link.fingerprint, name: link.name, addresses: link.addresses, port: link.port))
        closeSession(device.id)
        codes[device.id] = link.code
        requested = device.id
        return true
    }

    func add(_ found: DiscoveredDevice) -> SavedDevice {
        store.add(SavedDevice(fingerprint: found.fingerprint, name: found.name, model: found.model, addresses: found.addresses, port: found.port))
    }

    /// What people type or paste: an address, `address:port`, a device name, or a pairing link.
    static func parse(_ input: String) -> SavedDevice? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: \.isWhitespace), !text.contains("/") else { return nil }
        // An IPv6 address has several colons and no port here.
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 2 {
            guard !parts[0].isEmpty, let port = UInt16(parts[1]) else { return nil }
            return SavedDevice(name: String(parts[0]), addresses: [String(parts[0])], port: port)
        }
        return SavedDevice(name: text, addresses: [text], port: Wire.defaultPort)
    }

    static func canAdd(_ input: String) -> Bool { parse(input) != nil || URL(string: input).flatMap(PairingLink.init(url:)) != nil }

    /// Adds it and opens its page.
    func add(_ input: String) -> Bool {
        if let url = URL(string: input.trimmingCharacters(in: .whitespacesAndNewlines)), open(url) { return true }
        guard let device = Self.parse(input) else { return false }
        requested = store.add(device).id
        return true
    }

    /// Tailnet machines the connected computers told us about.
    var knownPeers: [TailnetPeer] {
        var seen: Set<String> = []
        return sessions.values.flatMap { $0.info?.peers ?? [] }.filter { seen.insert($0.id).inserted }
    }

    /// Discovered computers that are not in the list yet.
    var newcomers: [DiscoveredDevice] {
        let prints = Set(store.devices.compactMap { d in d.key.map(DeviceIdentity.fingerprint) ?? d.fingerprint })
        let addresses = Set(store.devices.flatMap(\.addresses))
        return (discovery.nearby + discovery.tailnet).filter { found in
            !(found.fingerprint.map(prints.contains) ?? false) && addresses.isDisjoint(with: found.addresses)
        }
    }

    /// A magic packet must be broadcast on the sleeping computer's own network,
    /// so ask every other computer that is awake to send it.
    func wake(_ device: SavedDevice) async -> Bool {
        let helpers = store.devices.filter { other in
            guard other.id != device.id, other.key != nil, case .online = store.reachability[other.id] else { return false }
            return true
        }
        var asked = false
        for helper in helpers {
            guard let hit = await Prober.firstReachable(helper.addresses, port: helper.port),
                  let link = try? await ControlLink.connect(to: hit.endpoint, identity: identity, me: me, expectedKey: helper.key, code: { _ in nil })
            else { continue }
            try? await link.sendAndWait(.wake(macs: device.macs))
            try? await Task.sleep(for: .milliseconds(300))
            link.close()
            asked = true
        }
        return asked
    }
}

extension Reachability {
    var label: String {
        switch self {
        case .unknown, .checking: "检查中"
        case .online: "在线"
        case .offline: "离线"
        }
    }

    var isOnline: Bool { if case .online = self { true } else { false } }
}
