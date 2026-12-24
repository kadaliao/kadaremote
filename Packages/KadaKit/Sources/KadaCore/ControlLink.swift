import CryptoKit
import Foundation
import Network

public enum TrustDecision: Sendable, Equatable {
    case trusted
    case needsCode
    case denied(String)
}

/// Host-side policy for who may connect.
public protocol LinkAuthority: Sendable {
    func decide(key: Data, peer: PeerDescription, from endpoint: NWEndpoint?) async -> TrustDecision
    /// nil while pairing is unavailable (for example, after too many failures).
    func pairingCode() async -> String?
    func codeAccepted(key: Data, peer: PeerDescription) async
    /// Returns how many attempts are left before the code changes.
    func codeRejected() async -> Int
}

/// Authenticated, encrypted, ordered message channel over TCP.
public final class ControlLink: @unchecked Sendable {
    public typealias Incoming = (message: ControlMessage, attachment: Data)

    public let peerKey: Data
    public let peer: PeerDescription
    public let purpose: LinkPurpose
    public let keys: SessionKeys
    public let isHost: Bool
    public let remoteEndpoint: NWEndpoint?
    public let messages: AsyncThrowingStream<Incoming, Error>

    private let transport: FramedConnection
    private let lock = NSLock()
    private var sealer: StreamCipher
    private var opener: StreamCipher
    private let continuation: AsyncThrowingStream<Incoming, Error>.Continuation
    private var reader: Task<Void, Never>?

    static let maxFrame = 32 << 20

    private init(transport: FramedConnection, keys: SessionKeys, isHost: Bool, sealer: StreamCipher, opener: StreamCipher,
                 peerKey: Data, peer: PeerDescription, purpose: LinkPurpose) {
        self.transport = transport
        self.keys = keys
        self.isHost = isHost
        self.sealer = sealer
        self.opener = opener
        self.peerKey = peerKey
        self.peer = peer
        self.purpose = purpose
        remoteEndpoint = transport.remoteEndpoint
        (messages, continuation) = AsyncThrowingStream.makeStream()
        reader = Task { [weak self, transport] in
            do {
                while !Task.isCancelled {
                    let frame = try await transport.receive(limit: Self.maxFrame)
                    guard let self else { return }
                    let plain = try self.lock.sync { try self.opener.open(frame) }
                    if let incoming = try ControlCodec.decode(plain) { self.continuation.yield(incoming) }
                }
            } catch {
                self?.continuation.finish(throwing: error)
                transport.cancel()
            }
        }
    }

    deinit { close() }

    public func close() {
        reader?.cancel()
        transport.cancel()
        continuation.finish()
    }

    /// Queues a message. Order is the call order; errors end `messages`.
    public func send(_ message: ControlMessage, attachment: Data = Data()) {
        lock.sync {
            guard let plain = try? ControlCodec.encode(message, attachment: attachment),
                  let frame = try? sealer.seal(plain) else { return }
            transport.send(frame) { _ in }
        }
    }

    /// Sends and waits until the network stack took the data, so bulk senders don't pile up memory.
    public func sendAndWait(_ message: ControlMessage, attachment: Data = Data()) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            lock.sync {
                do {
                    let frame = try sealer.seal(ControlCodec.encode(message, attachment: attachment))
                    transport.send(frame) { error in
                        if let error { done.resume(throwing: error) } else { done.resume() }
                    }
                } catch { done.resume(throwing: error) }
            }
        }
    }

    // MARK: Viewer side

    /// `expectedKey` is the host key saved when pairing, `expectedFingerprint` comes from a QR code.
    /// `code` is asked for the pairing code (with the attempts left after a wrong one); nil cancels.
    public static func connect(
        to endpoint: NWEndpoint, identity: DeviceIdentity, me: PeerDescription, purpose: LinkPurpose = .control,
        expectedKey: Data? = nil, expectedFingerprint: String? = nil, timeout: Duration = .seconds(8),
        code: @escaping @Sendable (_ attemptsLeft: Int?) async -> String?
    ) async throws -> ControlLink {
        let transport = FramedConnection(NWConnection(to: endpoint, using: FramedConnection.parameters))
        return try await withTaskCancellationHandler {
            do {
                return try await handshake(transport, identity, me, purpose, expectedKey, expectedFingerprint, timeout, code)
            } catch {
                transport.cancel()
                throw error
            }
        } onCancel: { transport.cancel() }
    }

    private static func handshake(
        _ transport: FramedConnection, _ identity: DeviceIdentity, _ me: PeerDescription, _ purpose: LinkPurpose,
        _ expectedKey: Data?, _ expectedFingerprint: String?, _ timeout: Duration,
        _ code: @Sendable (Int?) async -> String?
    ) async throws -> ControlLink {
        try await transport.start(timeout: timeout)
        let deadline = transport.expire(after: timeout)
        defer { deadline.cancel() }

        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let clientHello = try JSONEncoder().encode(Hello(v: Wire.version, e: ephemeral.publicKey.rawRepresentation, n: randomBytes(16)))
        transport.send(clientHello) { _ in }
        let serverHello = try await transport.receive(limit: 4096)
        let hello = try JSONDecoder().decode(Hello.self, from: serverHello)
        guard hello.v == Wire.version else { throw HandshakeError.version(hello.v) }
        let keys = try SessionKeys(ephemeral: ephemeral, remote: hello.e, clientHello: clientHello, serverHello: serverHello)
        var sealer = StreamCipher(key: keys.controlC2H), opener = StreamCipher(key: keys.controlH2C)

        let host = try JSONDecoder().decode(AuthMessage.self, from: opener.open(try await transport.receive(limit: 4096)))
        guard try Curve25519.Signing.PublicKey(rawRepresentation: host.key).isValidSignature(host.sig, for: keys.hostPayload())
        else { throw HandshakeError.badSignature }
        if let expectedKey, expectedKey != host.key { throw HandshakeError.identityChanged }
        if let expectedFingerprint, expectedFingerprint != DeviceIdentity.fingerprint(host.key) { throw HandshakeError.identityChanged }

        // A first contact outside the tailnet has nothing vouching for the host, so insist on the code.
        let insist = expectedKey == nil && !transport.remoteIsTailnetOrLocal
        let signature = try identity.key.signature(for: keys.clientPayload(host: host.key))
        var mine = AuthMessage(key: identity.publicKey, sig: signature, peer: me, purpose: purpose)
        mine.insistOnCode = insist
        transport.send(try sealer.seal(JSONEncoder().encode(mine))) { _ in }

        var proofKey: SymmetricKey?
        while true {
            let verdict = try JSONDecoder().decode(AuthVerdict.self, from: opener.open(try await transport.receive(limit: 4096)))
            switch verdict.status {
            case .ok:
                if let proofKey {
                    let expected = keys.proof(proofKey, role: "host", host: host.key, client: identity.publicKey)
                    guard verdict.proof == expected else { throw HandshakeError.badSignature }
                } else if insist {
                    throw HandshakeError.badSignature
                }
                return ControlLink(transport: transport, keys: keys, isHost: false, sealer: sealer, opener: opener,
                                   peerKey: host.key, peer: host.peer, purpose: purpose)
            case .denied:
                throw HandshakeError.denied(verdict.message ?? "")
            case .codeRequired, .wrongCode:
                deadline.cancel()
                guard let entered = await code(verdict.status == .wrongCode ? verdict.attemptsLeft ?? 0 : nil)
                else { throw CancellationError() }
                let key = keys.codeKey(PairingCode.normalize(entered))
                proofKey = key
                let proof = CodeProof(proof: keys.proof(key, role: "client", host: host.key, client: identity.publicKey))
                transport.send(try sealer.seal(JSONEncoder().encode(proof))) { _ in }
            }
        }
    }

    // MARK: Host side

    public static func accept(_ connection: NWConnection, identity: DeviceIdentity, me: PeerDescription,
                              authority: any LinkAuthority) async throws -> ControlLink {
        let transport = FramedConnection(connection)
        do {
            return try await serve(transport, identity, me, authority)
        } catch {
            transport.finishThenCancel()
            throw error
        }
    }

    private static func serve(_ transport: FramedConnection, _ identity: DeviceIdentity, _ me: PeerDescription,
                              _ authority: any LinkAuthority) async throws -> ControlLink {
        try await transport.start(timeout: .seconds(8))
        var deadline = transport.expire(after: .seconds(8))
        defer { deadline.cancel() }

        let clientHello = try await transport.receive(limit: 4096)
        let hello = try JSONDecoder().decode(Hello.self, from: clientHello)
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let serverHello = try JSONEncoder().encode(Hello(v: Wire.version, e: ephemeral.publicKey.rawRepresentation, n: randomBytes(16)))
        transport.send(serverHello) { _ in }
        guard hello.v == Wire.version else { throw HandshakeError.version(hello.v) }
        let keys = try SessionKeys(ephemeral: ephemeral, remote: hello.e, clientHello: clientHello, serverHello: serverHello)
        var sealer = StreamCipher(key: keys.controlH2C), opener = StreamCipher(key: keys.controlC2H)

        let mine = AuthMessage(key: identity.publicKey, sig: try identity.key.signature(for: keys.hostPayload()), peer: me)
        transport.send(try sealer.seal(JSONEncoder().encode(mine))) { _ in }
        let client = try JSONDecoder().decode(AuthMessage.self, from: opener.open(try await transport.receive(limit: 4096)))
        guard try Curve25519.Signing.PublicKey(rawRepresentation: client.key)
            .isValidSignature(client.sig, for: keys.clientPayload(host: identity.publicKey))
        else { throw HandshakeError.badSignature }

        func reply(_ verdict: AuthVerdict) throws {
            transport.send(try sealer.seal(JSONEncoder().encode(verdict))) { _ in }
        }
        func link() -> ControlLink {
            ControlLink(transport: transport, keys: keys, isHost: true, sealer: sealer, opener: opener,
                        peerKey: client.key, peer: client.peer, purpose: client.purpose ?? .control)
        }

        var decision = await authority.decide(key: client.key, peer: client.peer, from: transport.remoteEndpoint)
        if decision == .trusted, client.insistOnCode == true { decision = .needsCode }
        switch decision {
        case .trusted:
            try reply(AuthVerdict(status: .ok))
            return link()
        case .denied(let why):
            try reply(AuthVerdict(status: .denied, message: why))
            throw HandshakeError.denied(why)
        case .needsCode:
            try reply(AuthVerdict(status: .codeRequired))
        }

        while true {
            deadline.cancel()
            deadline = transport.expire(after: .seconds(300))
            let offered = try JSONDecoder().decode(CodeProof.self, from: opener.open(try await transport.receive(limit: 4096))).proof
            // Read the code only now: it may have rotated while the user was typing.
            guard let code = await authority.pairingCode() else {
                let why = "配对码输错太多次，请一分钟后再试"
                try reply(AuthVerdict(status: .denied, message: why))
                throw HandshakeError.denied(why)
            }
            let key = keys.codeKey(code)
            let expected = keys.proof(key, role: "client", host: identity.publicKey, client: client.key)
            if constantTimeEqual(offered, expected) {
                await authority.codeAccepted(key: client.key, peer: client.peer)
                try reply(AuthVerdict(status: .ok, proof: keys.proof(key, role: "host", host: identity.publicKey, client: client.key)))
                return link()
            }
            let left = await authority.codeRejected()
            try reply(AuthVerdict(status: .wrongCode, attemptsLeft: left))
        }
    }

    private static func randomBytes(_ n: Int) -> Data {
        var rng = SystemRandomNumberGenerator()
        return Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &rng) })
    }

    private static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        a.count == b.count && zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

/// Length-prefixed frames on an NWConnection.
final class FramedConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "kada.tcp", qos: .userInitiated)

    static var parameters: NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.keepaliveInterval = 3
        tcp.keepaliveCount = 3
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.includePeerToPeer = false
        return parameters
    }

    init(_ connection: NWConnection) { self.connection = connection }

    var remoteEndpoint: NWEndpoint? { connection.currentPath?.remoteEndpoint ?? connection.endpoint }

    var remoteIsTailnetOrLocal: Bool {
        guard let address = remoteEndpoint.flatMap(SocketAddress.init(endpoint:)) else { return false }
        return address.isTailnet || address.isLoopback
    }

    func start(timeout: Duration) async throws {
        let once = Once()
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: once.run { done.resume() }
                case .failed(let error): once.run { done.resume(throwing: error) }
                case .cancelled: once.run { done.resume(throwing: CancellationError()) }
                default: break
                }
            }
            connection.start(queue: queue)
            let seconds = Double(timeout.components.seconds)
            queue.asyncAfter(deadline: .now() + seconds) { [connection] in
                once.run {
                    done.resume(throwing: NWError.posix(.ETIMEDOUT))
                    connection.cancel()
                }
            }
        }
    }

    /// Cancels the connection unless the returned task is cancelled first.
    func expire(after timeout: Duration) -> Task<Void, Never> {
        Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            self?.cancel()
        }
    }

    func send(_ frame: Data, completion: @escaping @Sendable (Error?) -> Void) {
        var out = Data(capacity: frame.count + 4)
        withUnsafeBytes(of: UInt32(frame.count).littleEndian) { out.append(contentsOf: $0) }
        out.append(frame)
        connection.send(content: out, completion: .contentProcessed { completion($0) })
    }

    func receive(limit: Int) async throws -> Data {
        let head = try await read(4)
        var r = ByteReader(head)
        let count = Int(try r.u32())
        guard count > 0, count <= limit else { throw HandshakeError.malformed }
        return try await read(count)
    }

    private func read(_ count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { done in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let data, data.count == count { done.resume(returning: data) }
                else { done.resume(throwing: error ?? NWError.posix(.ECONNRESET)) }
            }
        }
    }

    func cancel() { connection.cancel() }

    /// Lets the last reply leave before closing.
    func finishThenCancel() {
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [connection] _ in
            connection.cancel()
        })
    }
}

/// Runs its closure at most once, whichever thread gets there first.
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func run(_ body: () -> Void) {
        let first = lock.sync { () -> Bool in defer { done = true }; return !done }
        if first { body() }
    }
}
