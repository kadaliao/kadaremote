import CoreGraphics
import Foundation
import KadaCore
import Network
import Observation

/// How a session looks when it opens.
public enum QualityLevel: String, Codable, Sendable, CaseIterable, Identifiable {
    case saver, standard, high, original
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .saver: "省流"
        case .standard: "标准"
        case .high: "高清"
        case .original: "原画"
        }
    }

    public var detail: String {
        switch self {
        case .saver: "720p，最高 2 Mbps"
        case .standard: "1080p，最高 8 Mbps"
        case .high: "2K，最高 25 Mbps"
        case .original: "电脑原始分辨率，最高 80 Mbps"
        }
    }

    var maxDimension: Int {
        switch self {
        case .saver: 1280
        case .standard: 1920
        case .high: 2560
        case .original: 0
        }
    }

    var maxKbps: Int {
        switch self {
        case .saver: 2_000
        case .standard: 8_000
        case .high: 25_000
        case .original: 80_000
        }
    }
}

/// Text size on a fitted display.
public enum FittedText: String, Codable, Sendable, CaseIterable, Identifiable {
    case large, medium, small
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .large: "大字"
        case .medium: "标准"
        case .small: "更多内容"
        }
    }

    /// Points on the computer per point on this screen.
    public func scale(phone: Bool) -> Double {
        switch self {
        case .large: phone ? 1.25 : 0.85
        case .medium: phone ? 1.5 : 1
        case .small: phone ? 1.9 : 1.25
        }
    }

    public func size(for area: CGSize, phone: Bool) -> (width: Int, height: Int) {
        let k = max(scale(phone: phone), FittedLimits.shortSide / max(1, min(area.width, area.height)))
        return (Int((area.width * k).rounded()) & ~1, Int((area.height * k).rounded()) & ~1)
    }
}

/// How large a virtual display is.
public enum VirtualSize: String, Codable, Sendable, CaseIterable, Identifiable {
    /// As large as the computer's own display, so nothing on it changes place.
    case computer
    /// The shape of the device in the user's hand; `FittedText` sets how much fits on it.
    case device
    case compact, desktop, large
    /// The device held upright, for pages that are read rather than worked on.
    case upright
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .computer: "和电脑一样"
        case .device: "适配这台设备"
        case .compact: "1440×900"
        case .desktop: "1920×1080"
        case .large: "2560×1440"
        case .upright: "竖屏"
        }
    }

    /// Follows the device, so the text size can be chosen.
    public var isShaped: Bool { self == .device || self == .upright }

    public func points(for area: CGSize, text: FittedText, phone: Bool) -> (width: Int, height: Int) {
        switch self {
        case .computer: (0, 0)
        case .device: text.size(for: area, phone: phone)
        case .upright: text.size(for: CGSize(width: min(area.width, area.height), height: max(area.width, area.height)), phone: phone)
        case .compact: (1440, 900)
        case .desktop: (1920, 1080)
        case .large: (2560, 1440)
        }
    }
}

public struct DevicePreferences: Codable, Sendable, Equatable {
    public var quality = QualityLevel.high
    public var fps = 60
    public var audio = true
    /// Open on a virtual display instead of the computer's own. nil until someone chooses.
    public var fit: Bool?
    public var fittedText = FittedText.medium
    // Optional because devices saved before 0.3 don't have them.
    public var virtualSize: VirtualSize?
    /// The virtual display stands beside the computer's own instead of replacing them.
    public var extends: Bool?
    /// Black out the computer's own displays while connected.
    public var shield: Bool?
    public var lockAfter: Bool?

    public init() {}

    public var usesVirtual: Bool { fit ?? false }

    /// `modern` hosts know virtual displays that stand beside the others.
    public func virtualDisplay(for area: CGSize, phone: Bool, modern: Bool) -> DisplaySelection {
        // Older hosts can't tell their own size.
        let size = virtualSize ?? .computer
        let (w, h) = (size == .computer && !modern ? .desktop : size).points(for: area, text: fittedText, phone: phone)
        return modern ? .virtual(width: w, height: h, extends: extends ?? false) : .fitted(width: w, height: h)
    }

    public func stream(viewOnly: Bool) -> StreamSettings {
        StreamSettings(maxDimension: quality.maxDimension, fps: quality == .saver ? min(fps, 30) : fps, maxKbps: quality.maxKbps, audio: audio, viewOnly: viewOnly,
                       shield: shield == true ? true : nil, lockAfter: shield == true ? lockAfter ?? true : nil)
    }
}

/// Which ports of a computer appear on this device.
public struct PortChoices: Codable, Sendable, Equatable {
    /// Those of the programs the user is working on, for as long as they run.
    public var automatic = false
    /// Switched on or off one by one, which counts more than `automatic`.
    public var single: [Int: Bool] = [:]

    public init() {}

    public var wantsAny: Bool { automatic || single.values.contains(true) }

    public func wants(_ port: Int, _ listening: ListeningPort?) -> Bool { single[port] ?? (automatic && listening?.usual == true) }

    /// Forgets the single choice where it makes no difference, so that the port follows `automatic` again.
    mutating func set(_ port: Int, _ on: Bool, _ listening: ListeningPort?) {
        single[port] = nil
        if wants(port, listening) != on { single[port] = on }
    }
}

public struct SavedDevice: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    /// The host's public key; nil until the first successful connection.
    public var key: Data?
    /// From a QR code, checked on the first connection.
    public var fingerprint: String?
    public var name: String
    public var customName: String?
    public var model: String
    public var os: String
    public var addresses: [String]
    public var port: UInt16
    public var macs: [String]
    public var lastConnected: Date?
    public var preferences: DevicePreferences
    // Optional because devices saved before 0.5 don't have it.
    public var ports: PortChoices?

    public init(id: UUID = UUID(), key: Data? = nil, fingerprint: String? = nil, name: String, model: String = "", os: String = "",
                addresses: [String], port: UInt16 = Wire.defaultPort, macs: [String] = []) {
        self.id = id; self.key = key; self.fingerprint = fingerprint; self.name = name; self.model = model; self.os = os
        self.addresses = addresses; self.port = port; self.macs = macs; preferences = DevicePreferences()
    }

    public var title: String { customName ?? name }
    public var isLaptop: Bool { model.lowercased().contains("book") }
}

public enum Reachability: Sendable, Equatable { case unknown, checking, online(milliseconds: Int), offline }

/// Opens plain TCP connections to find which address answers first.
public enum Prober {
    public static func firstReachable(_ addresses: [String], port: UInt16, timeout: Duration = .seconds(4)) async -> (endpoint: NWEndpoint, milliseconds: Int)? {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return nil }
        return await withTaskGroup(of: (NWEndpoint, Int)?.self) { group in
            for (i, address) in addresses.enumerated() {
                group.addTask {
                    // A short head start for the preferred address.
                    try? await Task.sleep(for: .milliseconds(i * 120))
                    return await probe(.hostPort(host: NWEndpoint.Host(address), port: nwPort), timeout: timeout)
                }
            }
            for await result in group { if let result { group.cancelAll(); return result } }
            return nil
        }
    }

    private static func probe(_ endpoint: NWEndpoint, timeout: Duration) async -> (NWEndpoint, Int)? {
        let connection = NWConnection(to: endpoint, using: .tcp), started = MonoClock.micros()
        let states = AsyncStream<Bool> { stream in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: stream.yield(true); stream.finish()
                case .failed, .cancelled: stream.yield(false); stream.finish()
                default: break
                }
            }
            connection.start(queue: .global(qos: .userInitiated))
        }
        let expiry = Task { try await Task.sleep(for: timeout); connection.cancel() }
        defer { expiry.cancel(); connection.cancel() }
        return await withTaskCancellationHandler {
            for await ready in states where ready { return (endpoint, Int((MonoClock.micros() - started) / 1000)) }
            return nil
        } onCancel: { connection.cancel() }
    }
}

/// Computers this viewer knows, saved between launches.
@MainActor
@Observable
public final class DeviceStore {
    public private(set) var devices: [SavedDevice] = []
    public private(set) var reachability: [UUID: Reachability] = [:]
    @ObservationIgnored private let file: URL
    @ObservationIgnored private let thumbnails: URL

    public init(directory: URL = URL.applicationSupportDirectory.appending(path: "KadaRemote", directoryHint: .isDirectory)) {
        file = directory.appending(path: "devices.json")
        thumbnails = directory.appending(path: "Thumbnails", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: thumbnails, withIntermediateDirectories: true)
        devices = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([SavedDevice].self, from: $0) } ?? []
    }

    private func save() {
        if let data = try? JSONEncoder().encode(devices) { try? data.write(to: file, options: .atomic) }
    }

    public func device(_ id: UUID) -> SavedDevice? { devices.first { $0.id == id } }

    /// Adds a computer, or updates the entry that already stands for it.
    @discardableResult
    public func add(_ device: SavedDevice) -> SavedDevice {
        if let i = devices.firstIndex(where: { existing in
            if let a = existing.key, let b = device.key { return a == b }
            if let print = device.fingerprint, let key = existing.key { return DeviceIdentity.fingerprint(key) == print }
            return !Set(existing.addresses).isDisjoint(with: device.addresses) && existing.port == device.port
        }) {
            devices[i].addresses = device.addresses + devices[i].addresses.filter { !device.addresses.contains($0) }
            if devices[i].key == nil { devices[i].fingerprint = device.fingerprint }
            save()
            return devices[i]
        }
        devices.append(device)
        save()
        return device
    }

    public func update(_ id: UUID, _ change: (inout SavedDevice) -> Void) {
        guard let i = devices.firstIndex(where: { $0.id == id }) else { return }
        var copy = devices[i]
        change(&copy)
        guard copy != devices[i] else { return }
        devices[i] = copy
        save()
    }

    public func remove(_ id: UUID) {
        devices.removeAll { $0.id == id }
        reachability[id] = nil
        try? FileManager.default.removeItem(at: thumbnailURL(id))
        save()
    }

    public func setReachability(_ id: UUID, _ value: Reachability) { reachability[id] = value }

    /// Asks every computer whether it answers.
    public func refresh() async {
        await withTaskGroup(of: (UUID, Reachability).self) { group in
            for d in devices {
                if reachability[d.id] == nil { reachability[d.id] = .checking }
                group.addTask {
                    let hit = await Prober.firstReachable(d.addresses, port: d.port, timeout: .seconds(3))
                    return (d.id, hit.map { .online(milliseconds: $0.milliseconds) } ?? .offline)
                }
            }
            for await (id, state) in group where !Task.isCancelled && device(id) != nil { reachability[id] = state }
        }
    }

    public func thumbnailURL(_ id: UUID) -> URL { thumbnails.appending(path: "\(id.uuidString).jpg") }
    public func saveThumbnail(_ id: UUID, _ jpeg: Data) { try? jpeg.write(to: thumbnailURL(id), options: .atomic) }
}

/// A computer found nearby or on the tailnet that is not saved yet.
public struct DiscoveredDevice: Sendable, Equatable, Identifiable {
    public var name: String
    public var model: String
    public var addresses: [String]
    public var port: UInt16
    public var fingerprint: String?
    public var viaTailnet: Bool
    public var id: String { fingerprint ?? addresses.first ?? name }
}

@MainActor
@Observable
public final class Discovery {
    public private(set) var nearby: [DiscoveredDevice] = []
    public private(set) var tailnet: [DiscoveredDevice] = []
    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private var resolving: [String: Task<Void, Never>] = [:]

    public init() {}

    public func start() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: Wire.bonjourType, domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let found = results.map { ($0.endpoint, $0.metadata) }
            Task { @MainActor in self?.changed(found) }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    public func stop() {
        browser?.cancel()
        browser = nil
        for t in resolving.values { t.cancel() }
        resolving = [:]
    }

    /// Checks which tailnet machines run KadaRemote.
    public func probe(peers: [TailnetPeer], port: UInt16 = Wire.defaultPort) async {
        let found = await withTaskGroup(of: DiscoveredDevice?.self) { group in
            for p in peers where p.online {
                group.addTask {
                    guard await Prober.firstReachable([p.address], port: port, timeout: .seconds(3)) != nil else { return nil }
                    return DiscoveredDevice(name: p.name, model: "", addresses: [p.address, p.dnsName].filter { !$0.isEmpty }, port: port, fingerprint: nil, viaTailnet: true)
                }
            }
            var out: [DiscoveredDevice] = []
            for await d in group { if let d { out.append(d) } }
            return out
        }
        tailnet = found.sorted { $0.name < $1.name }
    }

    private func changed(_ results: [(NWEndpoint, NWBrowser.Result.Metadata)]) {
        var names: Set<String> = []
        for (endpoint, metadata) in results {
            guard case .service(let name, _, _, _) = endpoint else { continue }
            names.insert(name)
            guard resolving[name] == nil else { continue }
            let record: NWTXTRecord? = if case .bonjour(let r) = metadata { r } else { nil }
            let fingerprint = record?["f"], model = record?["m"] ?? ""
            resolving[name] = Task { [weak self] in
                guard let address = await Self.resolve(endpoint), !Task.isCancelled else { self?.resolving[name] = nil; return }
                self?.nearby.removeAll { $0.name == name }
                self?.nearby.append(DiscoveredDevice(name: name, model: model, addresses: [address.ip], port: address.port, fingerprint: fingerprint, viaTailnet: false))
            }
        }
        nearby.removeAll { !names.contains($0.name) }
        for name in resolving.keys where !names.contains(name) { resolving.removeValue(forKey: name)?.cancel() }
    }

    /// Connects once to learn the address behind a Bonjour name; IPv4 so it can be saved.
    private static func resolve(_ endpoint: NWEndpoint) async -> (ip: String, port: UInt16)? {
        let parameters = NWParameters.tcp
        (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        let connection = NWConnection(to: endpoint, using: parameters)
        let ready = AsyncStream<NWEndpoint?> { stream in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: stream.yield(connection.currentPath?.remoteEndpoint); stream.finish()
                case .failed, .cancelled: stream.yield(nil); stream.finish()
                default: break
                }
            }
            connection.start(queue: .global())
        }
        let expiry = Task { try await Task.sleep(for: .seconds(5)); connection.cancel() }
        defer { expiry.cancel(); connection.cancel() }
        for await endpoint in ready {
            guard let endpoint, case .hostPort(_, let port) = endpoint, let address = SocketAddress(endpoint: endpoint) else { return nil }
            return (address.ip, port.rawValue)
        }
        return nil
    }
}

public enum LocalNetwork {
    /// Whether this device itself is on a tailnet right now.
    public static var hasTailnetAddress: Bool {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return false }
        defer { freeifaddrs(list) }
        return sequence(first: list, next: { $0?.pointee.ifa_next }).contains { item in
            guard let item, let address = item.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { return false }
            let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            return ip & 0xffc0_0000 == 0x6440_0000
        }
    }
}
