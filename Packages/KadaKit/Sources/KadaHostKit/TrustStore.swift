#if os(macOS)
import Foundation

public struct TrustedDevice: Codable, Sendable, Equatable, Identifiable {
    public enum Origin: String, Codable, Sendable { case code, tailnet }
    public var key: Data
    public var name: String
    public var model: String
    public var origin: Origin
    public var added: Date
    public var lastSeen: Date
    public var id: Data { key }
}

/// Devices allowed to connect without a code.
struct TrustStore {
    private let file: URL
    private(set) var devices: [TrustedDevice]

    init(directory: URL) {
        file = directory.appending(path: "trusted.json")
        devices = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([TrustedDevice].self, from: $0) } ?? []
    }

    func contains(_ key: Data) -> Bool { devices.contains { $0.key == key } }

    mutating func remember(key: Data, name: String, model: String, origin: TrustedDevice.Origin) {
        if let i = devices.firstIndex(where: { $0.key == key }) {
            devices[i].name = name
            devices[i].model = model
            devices[i].lastSeen = .now
        } else {
            devices.append(TrustedDevice(key: key, name: name, model: model, origin: origin, added: .now, lastSeen: .now))
        }
        save()
    }

    mutating func remove(_ key: Data) {
        devices.removeAll { $0.key == key }
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(devices) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}
#endif
