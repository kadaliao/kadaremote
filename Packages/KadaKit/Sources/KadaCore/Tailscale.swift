import Foundation

/// The parts of `tailscale status --json` and `tailscale whois --json` used here.
public struct TailscaleStatus: Sendable, Equatable {
    public var running: Bool
    public var selfUserID: Int64?
    public var selfAddresses: [String]
    public var selfDNSName: String
    public var peers: [TailnetPeer]
    /// How each peer that is being talked to is reached, by its Tailscale address.
    public var routes: [String: Route]

    public init(json: Data) throws {
        struct Node: Decodable {
            var ID: String?, HostName: String?, DNSName: String?, OS: String?
            var UserID: Int64?, TailscaleIPs: [String]?, Online: Bool?, ShareeNode: Bool?
            var Active: Bool?, CurAddr: String?, Relay: String?, PeerRelay: String?
        }
        struct Status: Decodable {
            var BackendState: String?
            var `Self`: Node?
            var Peer: [String: Node]?
        }
        let s = try JSONDecoder().decode(Status.self, from: json)
        running = s.BackendState == "Running"
        selfUserID = s.`Self`?.UserID
        selfAddresses = s.`Self`?.TailscaleIPs ?? []
        selfDNSName = Self.trimDot(s.`Self`?.DNSName ?? "")
        routes = [:]
        for node in (s.Peer ?? [:]).values where node.Active == true {
            // `Relay` names the peer's nearest server even while the connection is direct.
            let route: Route = if node.CurAddr?.isEmpty == false { Route(.direct) }
                else if let peer = node.PeerRelay, !peer.isEmpty { Route(.relay, via: peer) }
                else { Route(.relay, via: node.Relay.flatMap { $0.isEmpty ? nil : $0 }) }
            for ip in node.TailscaleIPs ?? [] { routes[ip] = route }
        }
        peers = (s.Peer ?? [:]).values.compactMap { node -> TailnetPeer? in
            guard node.ShareeNode != true, let ip = node.TailscaleIPs?.first else { return nil }
            let dns = Self.trimDot(node.DNSName ?? "")
            // Host names are often duplicated or localised; the DNS label is what the admin console shows.
            let name = dns.split(separator: ".").first.map(String.init) ?? node.HostName ?? ip
            return TailnetPeer(id: node.ID ?? ip, name: name, dnsName: dns, address: ip, os: node.OS ?? "", online: node.Online ?? false)
        }.sorted { ($0.online ? 0 : 1, $0.name) < ($1.online ? 0 : 1, $1.name) }
    }

    private static func trimDot(_ s: String) -> String { s.hasSuffix(".") ? String(s.dropLast()) : s }
}

public struct TailscaleWhois: Sendable, Equatable {
    public var userID: Int64
    public var tagged: Bool

    public init(json: Data) throws {
        struct Reply: Decodable {
            struct Node: Decodable { var User: Int64?; var Tags: [String]? }
            struct Profile: Decodable { var ID: Int64? }
            var Node: Node?
            var UserProfile: Profile?
        }
        let r = try JSONDecoder().decode(Reply.self, from: json)
        guard let id = r.UserProfile?.ID ?? r.Node?.User else { throw CocoaError(.coderValueNotFound) }
        userID = id
        tagged = !(r.Node?.Tags ?? []).isEmpty
    }
}

/// Contents of the QR code a host shows and of the links that open the app.
public struct PairingLink: Sendable, Equatable {
    public var name: String
    public var addresses: [String]
    public var port: UInt16
    public var fingerprint: String
    public var code: String?

    public init(name: String, addresses: [String], port: UInt16, fingerprint: String, code: String?) {
        self.name = name; self.addresses = addresses; self.port = port; self.fingerprint = fingerprint; self.code = code
    }

    public var url: URL {
        var c = URLComponents()
        c.scheme = "kadaremote"
        c.host = "pair"
        c.queryItems = [URLQueryItem(name: "n", value: name), URLQueryItem(name: "a", value: addresses.joined(separator: ",")),
                        URLQueryItem(name: "p", value: String(port)), URLQueryItem(name: "f", value: fingerprint)]
        if let code { c.queryItems?.append(URLQueryItem(name: "c", value: code)) }
        return c.url!
    }

    public init?(url: URL) {
        guard url.scheme == "kadaremote", url.host == "pair",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        func value(_ key: String) -> String? { items.first { $0.name == key }?.value }
        let addresses = (value("a") ?? "").split(separator: ",").map(String.init)
        guard !addresses.isEmpty, let fingerprint = value("f"), !fingerprint.isEmpty else { return nil }
        self.init(name: value("n") ?? addresses[0], addresses: addresses, port: value("p").flatMap(UInt16.init) ?? Wire.defaultPort,
                  fingerprint: fingerprint, code: value("c"))
    }
}
