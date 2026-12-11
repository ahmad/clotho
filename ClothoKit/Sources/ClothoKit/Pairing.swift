import Foundation

/// Non-secret connection profile for pairing a mobile client (iOS) with a Clotho machine over SSH.
/// NEVER carries private keys, passwords, passphrases, or push tokens.
public struct MachineProfile: Codable, Equatable, Hashable, Sendable {
    public static let defaultPort = 22

    public var host: String
    public var port: Int
    public var user: String
    public var label: String
    /// Optional SSH host-key SHA-256 fingerprint (`SHA256:<base64>`) for TOFU verification on the phone.
    public var hostKeyFingerprint: String?

    enum CodingKeys: String, CodingKey {
        case host, port, user, label
        case hostKeyFingerprint = "fp"
    }

    public init(host: String, port: Int = defaultPort, user: String, label: String, hostKeyFingerprint: String? = nil) {
        self.host = host
        self.port = port
        self.user = user
        self.label = label
        self.hostKeyFingerprint = hostKeyFingerprint
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        host = try c.decode(String.self, forKey: .host)
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? Self.defaultPort
        user = try c.decode(String.self, forKey: .user)
        label = try c.decode(String.self, forKey: .label)
        hostKeyFingerprint = try c.decodeIfPresent(String.self, forKey: .hostKeyFingerprint)
    }

    /// Standard `user@host` (or `ssh://user@host:port` when non-default port) SSH target representation.
    public var sshTarget: String {
        let base = "\(user)@\(host)"
        return port == Self.defaultPort ? base : "\(base):\(port)"
    }
}

/// Validation and decoding errors for `PairingInvite` and `MachineProfile`.
public enum PairingError: Error, LocalizedError, Equatable, Sendable {
    case unsupportedScheme(String?)
    case unsupportedHost(String?)
    case unsupportedVersion(Int)
    case missingField(String)
    case invalidHost(String)
    case invalidPort(Int)
    case invalidUser(String)
    case invalidLabel(String)
    case invalidFingerprint(String)
    case forbiddenSecretField(String)
    case malformedPayload

    public var errorDescription: String? {
        switch self {
        case .unsupportedScheme(let s): return "Unsupported pairing URL scheme: \(s ?? "none")"
        case .unsupportedHost(let h): return "Unsupported pairing URL action: \(h ?? "none")"
        case .unsupportedVersion(let v): return "Unsupported pairing invite version: \(v)"
        case .missingField(let f): return "Pairing invite is missing required field: \(f)"
        case .invalidHost(let h): return "Invalid host in pairing invite: \(DiffText.display(h))"
        case .invalidPort(let p): return "Invalid SSH port in pairing invite: \(p)"
        case .invalidUser(let u): return "Invalid SSH username in pairing invite: \(DiffText.display(u))"
        case .invalidLabel: return "Invalid machine label in pairing invite"
        case .invalidFingerprint: return "Invalid SSH host key fingerprint (expected SHA256:<base64>)"
        case .forbiddenSecretField(let k): return "Pairing invite rejected forbidden secret field: \(k)"
        case .malformedPayload: return "Malformed pairing invite payload"
        }
    }
}

/// Versioned QR / deep-link pairing payload (`clotho://pair?...` or compact JSON) shared by Mac & iOS.
/// Strictly carries non-secret connection details (`MachineProfile`) and rejects any secret fields.
public struct PairingInvite: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let urlScheme = "clotho"
    public static let urlHost = "pair"

    /// Parameter / key names that must NEVER appear in a pairing invite (defense-in-depth).
    public static let forbiddenSecretKeys: Set<String> = [
        "key", "private_key", "privatekey", "privkey", "secret", "password", "pass", "passphrase",
        "token", "auth", "auth_token", "bearer", "credential", "credentials", "pem", "identity",
    ]

    public var version: Int
    public var profile: MachineProfile

    enum CodingKeys: String, CodingKey {
        case version = "v"
        case host, port, user, label
        case hostKeyFingerprint = "fp"
    }

    public init(version: Int = currentVersion, profile: MachineProfile) throws {
        self.version = version
        self.profile = profile
        try validate()
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
        let host = try c.decode(String.self, forKey: .host)
        let port = try c.decodeIfPresent(Int.self, forKey: .port) ?? MachineProfile.defaultPort
        let user = try c.decode(String.self, forKey: .user)
        let label = try c.decode(String.self, forKey: .label)
        let fp = try c.decodeIfPresent(String.self, forKey: .hostKeyFingerprint)
        profile = MachineProfile(host: host, port: port, user: user, label: label, hostKeyFingerprint: fp)
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        try validate()
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encode(profile.host, forKey: .host)
        if profile.port != MachineProfile.defaultPort {
            try c.encode(profile.port, forKey: .port)
        }
        try c.encode(profile.user, forKey: .user)
        try c.encode(profile.label, forKey: .label)
        if let fp = profile.hostKeyFingerprint, !fp.isEmpty {
            try c.encode(fp, forKey: .hostKeyFingerprint)
        }
    }

    /// Validates all fields strictly against injection, control/bidi characters, out-of-range ports,
    /// and malformed SSH host-key fingerprints.
    public func validate() throws {
        guard version == Self.currentVersion else { throw PairingError.unsupportedVersion(version) }
        try Self.validateHost(profile.host)
        try Self.validatePort(profile.port)
        try Self.validateUser(profile.user)
        try Self.validateLabel(profile.label)
        if let fp = profile.hostKeyFingerprint, !fp.isEmpty {
            try Self.validateFingerprint(fp)
        }
    }

    /// Encodes as a canonical `clotho://pair?v=1&host=...&user=...&label=...` URL suitable for QR codes.
    public func url() throws -> URL {
        try validate()
        var components = URLComponents()
        components.scheme = Self.urlScheme
        components.host = Self.urlHost
        var items: [URLQueryItem] = [
            URLQueryItem(name: "v", value: String(version)),
            URLQueryItem(name: "host", value: profile.host),
        ]
        if profile.port != MachineProfile.defaultPort {
            items.append(URLQueryItem(name: "port", value: String(profile.port)))
        }
        items.append(URLQueryItem(name: "user", value: profile.user))
        items.append(URLQueryItem(name: "label", value: profile.label))
        if let fp = profile.hostKeyFingerprint, !fp.isEmpty {
            items.append(URLQueryItem(name: "fp", value: fp))
        }
        components.queryItems = items
        guard let url = components.url else { throw PairingError.malformedPayload }
        return url
    }

    /// Parses a `clotho://pair?...` URL, strictly rejecting unknown secret parameters or malformed fields.
    public init(url: URL) throws {
        guard let scheme = url.scheme?.lowercased(), scheme == Self.urlScheme else {
            throw PairingError.unsupportedScheme(url.scheme)
        }
        guard let urlHost = url.host?.lowercased(), urlHost == Self.urlHost else {
            throw PairingError.unsupportedHost(url.host)
        }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems else {
            throw PairingError.malformedPayload
        }

        var map: [String: String] = [:]
        for item in items {
            let key = item.name.lowercased()
            if Self.forbiddenSecretKeys.contains(key) {
                throw PairingError.forbiddenSecretField(item.name)
            }
            if let value = item.value {
                map[key] = value
            }
        }

        let version: Int
        if let rawV = map["v"] {
            guard let parsed = Int(rawV) else { throw PairingError.malformedPayload }
            version = parsed
        } else {
            version = Self.currentVersion
        }
        guard let host = map["host"], !host.isEmpty else { throw PairingError.missingField("host") }
        guard let user = map["user"], !user.isEmpty else { throw PairingError.missingField("user") }
        let label = (map["label"].flatMap { $0.isEmpty ? nil : $0 }) ?? host
        let port: Int
        if let rawPort = map["port"], !rawPort.isEmpty {
            guard let parsed = Int(rawPort) else { throw PairingError.invalidPort(-1) }
            port = parsed
        } else {
            port = MachineProfile.defaultPort
        }
        let fp = map["fp"].flatMap { $0.isEmpty ? nil : $0 }

        try self.init(
            version: version,
            profile: MachineProfile(host: host, port: port, user: user, label: label, hostKeyFingerprint: fp)
        )
    }

    /// Encodes as compact JSON suitable for clipboard or alternate QR/text transfer.
    public func jsonString() throws -> String {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(self)
        guard let string = String(data: data, encoding: .utf8) else { throw PairingError.malformedPayload }
        return string
    }

    /// Parses a JSON string payload, rejecting any forbidden secret keys before decoding.
    public init(jsonString: String) throws {
        guard let data = jsonString.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PairingError.malformedPayload
        }
        for key in raw.keys {
            if Self.forbiddenSecretKeys.contains(key.lowercased()) {
                throw PairingError.forbiddenSecretField(key)
            }
        }
        let decoded = try JSONDecoder().decode(PairingInvite.self, from: data)
        self = decoded
    }

    /// Parses either a `clotho://pair?...` URL or a JSON pairing payload.
    public init(string: String) throws {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw PairingError.malformedPayload }
        if trimmed.hasPrefix("{") {
            try self.init(jsonString: trimmed)
        } else if let url = URL(string: trimmed) {
            try self.init(url: url)
        } else {
            throw PairingError.malformedPayload
        }
    }

    /// Human-readable list of every field included in this invite, for transparent confirmation UI on Mac & iOS.
    public var summaryItems: [(label: String, value: String)] {
        var rows: [(String, String)] = [
            ("Machine", DiffText.display(profile.label)),
            ("Host", DiffText.display(profile.host)),
            ("Port", "\(profile.port)"),
            ("User", DiffText.display(profile.user)),
        ]
        if let fp = profile.hostKeyFingerprint, !fp.isEmpty {
            rows.append(("Host Key", DiffText.display(fp)))
        }
        return rows
    }

    /// Parses a saved SSH target string (`user@host`, `user@host:port`, or `host`) into `(user, host, port)`.
    public static func parseSSHTarget(_ target: String, defaultUser: String) -> (user: String, host: String, port: Int) {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        var user = defaultUser
        var remainder = trimmed
        if let at = remainder.lastIndex(of: "@") {
            let candidateUser = String(remainder[..<at])
            if !candidateUser.isEmpty { user = candidateUser }
            remainder = String(remainder[remainder.index(after: at)...])
        }
        var host = remainder
        var port = MachineProfile.defaultPort
        // Handle [ipv6]:port or host:port (avoid splitting bare IPv6 with multiple colons).
        if host.hasPrefix("["), let close = host.firstIndex(of: "]") {
            let bracketed = String(host[host.index(after: host.startIndex)..<close])
            let after = host[host.index(after: close)...]
            if after.hasPrefix(":"), let parsed = Int(after.dropFirst()) {
                host = bracketed
                port = parsed
            } else {
                host = bracketed
            }
        } else {
            let colons = host.filter { $0 == ":" }.count
            if colons == 1, let colon = host.lastIndex(of: ":"), let parsed = Int(host[host.index(after: colon)...]) {
                host = String(host[..<colon])
                port = parsed
            }
        }
        return (user, host, port)
    }

    // MARK: Validation Helpers

    private static func containsControlOrBidi(_ text: String) -> Bool {
        text.unicodeScalars.contains { s in
            let v = s.value
            return v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v)
                || (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v)
                || v == 0x200E || v == 0x200F || v == 0x061C
        }
    }

    private static func validateHost(_ host: String) throws {
        guard !host.isEmpty, host.count <= 253, !host.hasPrefix("-"), !containsControlOrBidi(host) else {
            throw PairingError.invalidHost(host)
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_:")
        guard host.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw PairingError.invalidHost(host)
        }
    }

    private static func validatePort(_ port: Int) throws {
        guard (1...65535).contains(port) else { throw PairingError.invalidPort(port) }
    }

    private static func validateUser(_ user: String) throws {
        guard !user.isEmpty, user.count <= 64, !user.hasPrefix("-"), !containsControlOrBidi(user) else {
            throw PairingError.invalidUser(user)
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard user.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw PairingError.invalidUser(user)
        }
    }

    private static func validateLabel(_ label: String) throws {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 80, !containsControlOrBidi(label) else {
            throw PairingError.invalidLabel(label)
        }
    }

    private static func validateFingerprint(_ fp: String) throws {
        guard fp.hasPrefix("SHA256:"), !containsControlOrBidi(fp) else {
            throw PairingError.invalidFingerprint(fp)
        }
        let b64 = String(fp.dropFirst("SHA256:".count))
        // OpenSSH SHA-256 fingerprint is 43 unpadded (or 44 padded) base64 characters.
        guard (43...44).contains(b64.count) else { throw PairingError.invalidFingerprint(fp) }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+/=")
        guard b64.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw PairingError.invalidFingerprint(fp)
        }
    }
}
