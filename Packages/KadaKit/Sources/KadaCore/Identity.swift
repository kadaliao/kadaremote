import CryptoKit
import Foundation

/// Long-term Ed25519 key of one installation.
public struct DeviceIdentity: Sendable {
    public let key: Curve25519.Signing.PrivateKey

    public init() { key = Curve25519.Signing.PrivateKey() }
    public init(rawKey: Data) throws { key = try Curve25519.Signing.PrivateKey(rawRepresentation: rawKey) }

    public var publicKey: Data { key.publicKey.rawRepresentation }

    #if os(macOS)
    public static var supportDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "KadaRemote", directoryHint: .isDirectory)
    }

    /// Loads the key from a 0600 file, creating it on first use.
    public static func loadOrCreate(in directory: URL = supportDirectory) throws -> DeviceIdentity {
        let file = directory.appending(path: "identity.key")
        if let raw = try? Data(contentsOf: file) { return try DeviceIdentity(rawKey: raw) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let identity = DeviceIdentity()
        guard FileManager.default.createFile(atPath: file.path, contents: identity.key.rawRepresentation,
                                             attributes: [.posixPermissions: 0o600])
        else { throw CocoaError(.fileWriteUnknown) }
        return identity
    }
    #else
    /// Loads the key from the Keychain, creating it on first use.
    public static func loadOrCreate() throws -> DeviceIdentity {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "com.kadaliao.kadaremote.identity",
            kSecAttrAccount: "ed25519",
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query.merging([kSecReturnData: true]) { $1 } as CFDictionary, &item)
        if status == errSecSuccess, let raw = item as? Data { return try DeviceIdentity(rawKey: raw) }
        guard status == errSecItemNotFound else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        let identity = DeviceIdentity()
        let add = SecItemAdd(query.merging([
            kSecValueData: identity.key.rawRepresentation,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]) { $1 } as CFDictionary, nil)
        guard add == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(add)) }
        return identity
    }
    #endif

    /// Short, readable form of a public key.
    public static func fingerprint(_ publicKey: Data) -> String {
        PairingCode.encode(Data(SHA256.hash(data: publicKey)), length: 16)
    }
}

/// Eight characters without look-alikes (no 0, 1, I, O): 40 bits.
public enum PairingCode {
    static let alphabet = Array("23456789ABCDEFGHJKLMNPQRSTUVWXYZ")
    public static let length = 8

    public static func random() -> String {
        var rng = SystemRandomNumberGenerator()
        return String((0..<length).map { _ in alphabet[Int.random(in: 0..<alphabet.count, using: &rng)] })
    }

    /// Drops spaces and dashes, uppercases, and maps characters people misread.
    public static func normalize(_ input: String) -> String {
        String(input.uppercased().compactMap { c -> Character? in alphabet.contains(c) ? c : nil }.prefix(length))
    }

    public static func display(_ code: String) -> String {
        code.count == length ? "\(code.prefix(4)) \(code.suffix(4))" : code
    }

    static func encode(_ data: Data, length: Int) -> String {
        var out = "", acc = 0, bits = 0
        for byte in data where out.count < length {
            acc = (acc << 8 | Int(byte)) & 0xffff
            bits += 8
            while bits >= 5, out.count < length {
                bits -= 5
                out.append(alphabet[(acc >> bits) & 31])
            }
        }
        return out
    }
}
