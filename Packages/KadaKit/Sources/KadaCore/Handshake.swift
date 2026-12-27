import CommonCrypto
import CryptoKit
import Foundation

public enum HandshakeError: Error, Equatable {
    case version(Int)
    case badSignature
    /// The host's key is not the one saved for it.
    case identityChanged
    case wrongCode(attemptsLeft: Int)
    case denied(String)
    case malformed
}

public enum LinkPurpose: String, Codable, Sendable { case control, files, terminal, ports }

struct Hello: Codable {
    var v: Int
    var e: Data
    var n: Data
}

public struct PeerDescription: Codable, Sendable, Equatable {
    public var name: String
    public var model: String
    public init(name: String, model: String) { self.name = name; self.model = model }
}

struct AuthMessage: Codable {
    var key: Data
    var sig: Data
    var peer: PeerDescription
    var purpose: LinkPurpose?
    /// Set by a viewer that cannot otherwise tell the host is genuine.
    var insistOnCode: Bool?
}

struct AuthVerdict: Codable {
    enum Status: String, Codable { case ok, codeRequired, wrongCode, denied }
    var status: Status
    var message: String?
    var attemptsLeft: Int?
    /// Host's proof that it knows the pairing code too.
    var proof: Data?
}

struct CodeProof: Codable { var proof: Data }

/// Keys both sides derive from the ephemeral exchange. Everything after the
/// two hellos is encrypted with them, and both identities sign `transcript`.
public struct SessionKeys: Sendable {
    let transcript: Data
    let controlC2H: SymmetricKey
    let controlH2C: SymmetricKey
    public let mediaC2H: SymmetricKey
    public let mediaH2C: SymmetricKey

    init(ephemeral: Curve25519.KeyAgreement.PrivateKey, remote: Data, clientHello: Data, serverHello: Data) throws {
        var hash = SHA256()
        hash.update(data: Data("kada-remote-1".utf8))
        for part in [clientHello, serverHello] {
            withUnsafeBytes(of: UInt32(part.count).littleEndian) { hash.update(bufferPointer: $0) }
            hash.update(data: part)
        }
        let transcript = Data(hash.finalize())
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: remote))
        func derive(_ label: String) -> SymmetricKey {
            shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: transcript, sharedInfo: Data(label.utf8), outputByteCount: 32)
        }
        self.transcript = transcript
        controlC2H = derive("control c2h"); controlH2C = derive("control h2c")
        mediaC2H = derive("media c2h"); mediaH2C = derive("media h2c")
    }

    func hostPayload() -> Data { Data("kada host".utf8) + transcript }
    func clientPayload(host: Data) -> Data { Data("kada client".utf8) + transcript + host }

    /// Stretched so that a recorded proof cannot be brute-forced while the code is valid.
    func codeKey(_ code: String) -> SymmetricKey {
        var out = [UInt8](repeating: 0, count: 32)
        let pass = Array(code.utf8CString.dropLast())
        _ = transcript.withUnsafeBytes { salt in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), pass, pass.count,
                                 salt.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                 CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 200_000, &out, out.count)
        }
        return SymmetricKey(data: out)
    }

    func proof(_ key: SymmetricKey, role: String, host: Data, client: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(role.utf8) + transcript + host + client, using: key))
    }
}

/// One direction of the ordered control channel: the nonce is a counter.
struct StreamCipher {
    let key: SymmetricKey
    private var counter: UInt64 = 0

    init(key: SymmetricKey) { self.key = key }

    private mutating func nextNonce() throws -> ChaChaPoly.Nonce {
        defer { counter += 1 }
        return try DatagramCipher.nonce(counter)
    }

    mutating func seal(_ data: Data) throws -> Data {
        let box = try ChaChaPoly.seal(data, using: key, nonce: nextNonce())
        return box.ciphertext + box.tag
    }

    mutating func open(_ data: Data) throws -> Data {
        guard data.count >= 16 else { throw HandshakeError.malformed }
        return try ChaChaPoly.open(.init(nonce: nextNonce(), ciphertext: data.dropLast(16), tag: data.suffix(16)), using: key)
    }
}

/// Media datagrams: type, connection id, packet number in the clear (but
/// authenticated), then ciphertext and tag. Rejects replays.
public final class DatagramCipher: @unchecked Sendable {
    public static let headerSize = 13
    public static let overhead = headerSize + 16

    private let sendKey: SymmetricKey
    private let receiveKey: SymmetricKey
    private let connectionID: UInt32
    private let lock = NSLock()
    private var nextPacket: UInt64 = 1
    private var highest: UInt64 = 0
    /// Bit i of word w: packet `(some multiple of 2048) + 64w + i` was seen. Holds the word of `highest` and the 31 before it.
    private var window = [UInt64](repeating: 0, count: 32)

    public init(connectionID: UInt32, sendKey: SymmetricKey, receiveKey: SymmetricKey) {
        self.connectionID = connectionID
        self.sendKey = sendKey
        self.receiveKey = receiveKey
    }

    static func nonce(_ counter: UInt64) throws -> ChaChaPoly.Nonce {
        var bytes = [UInt8](repeating: 0, count: 12)
        for i in 0..<8 { bytes[4 + i] = UInt8(truncatingIfNeeded: counter >> (8 * UInt64(i))) }
        return try ChaChaPoly.Nonce(data: bytes)
    }

    public static func connectionID(of datagram: Data) -> UInt32? {
        var r = ByteReader(datagram)
        _ = try? r.u8()
        return try? r.u32()
    }

    public func seal(_ type: DatagramType, _ payload: Data) throws -> Data {
        let number = lock.sync { () -> UInt64 in defer { nextPacket += 1 }; return nextPacket }
        var header = ByteWriter(capacity: Self.overhead + payload.count)
        header.u8(type.rawValue)
        header.u32(connectionID)
        header.u64(number)
        let box = try ChaChaPoly.seal(payload, using: sendKey, nonce: Self.nonce(number), authenticating: header.data)
        header.bytes(box.ciphertext)
        header.bytes(box.tag)
        return header.data
    }

    public func open(_ datagram: Data) throws -> (type: DatagramType, number: UInt64, payload: Data) {
        guard datagram.count >= Self.overhead else { throw HandshakeError.malformed }
        var r = ByteReader(datagram)
        guard let type = DatagramType(rawValue: try r.u8()), try r.u32() == connectionID else { throw HandshakeError.malformed }
        let number = try r.u64()
        guard lock.sync({ !seen(number) }) else { throw HandshakeError.malformed }
        let start = datagram.startIndex
        let payload = try ChaChaPoly.open(
            .init(nonce: Self.nonce(number),
                  ciphertext: datagram[(start + Self.headerSize)..<(datagram.endIndex - 16)],
                  tag: datagram.suffix(16)),
            using: receiveKey, authenticating: datagram.prefix(Self.headerSize))
        // Marked only once authenticated, so forged numbers cannot move the window.
        guard lock.sync({ mark(number) }) else { throw HandshakeError.malformed }
        return (type, number, payload)
    }

    private func seen(_ n: UInt64) -> Bool {
        if n > highest { return false }
        // Counted in words: the packets just under 2048 behind share theirs with the newest.
        if n == 0 || highest / 64 - n / 64 >= UInt64(window.count) { return true }
        return window[Int((n / 64) % UInt64(window.count))] & (1 << (n % 64)) != 0
    }

    private func mark(_ n: UInt64) -> Bool {
        if seen(n) { return false }
        if n > highest {
            let from = highest / 64, to = n / 64
            if to > from {
                for word in (from + 1)...max(from + 1, min(to, from + UInt64(window.count))) {
                    window[Int(word % UInt64(window.count))] = 0
                }
                if to - from > UInt64(window.count) { window = .init(repeating: 0, count: window.count) }
            }
            highest = n
        }
        window[Int((n / 64) % UInt64(window.count))] |= 1 << (n % 64)
        return true
    }
}
