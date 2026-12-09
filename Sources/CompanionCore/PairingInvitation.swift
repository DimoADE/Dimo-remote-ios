import Foundation

/// Text shown by the Host as QR and copyable connection code: `dimo-pairing:` (or legacy `vibex-pairing:`) + JSON.
public struct PairingInvitation: Decodable, Equatable, Sendable {
    public struct Reachability: Decodable, Equatable, Sendable {
        public let origin: String
        public let kind: String

        func isCloud(_ parsed: HostOrigin) -> Bool {
            parsed.isCloud || kind.lowercased() == "published"
        }
    }

    public static let prefix = "dimo-pairing:"
    public static let legacyPrefix = "vibex-pairing:"
    static let acceptedPrefixes = [prefix, legacyPrefix]
    public static let companionPreset = "companion"

    public let version: Int
    public let host_id: String
    public let preset: String
    public let expires_at: String
    public let pairing_id: String
    public let pairing_token: String
    public let reachability: [Reachability]

    public static func looksLikeInvitation(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return acceptedPrefixes.contains { trimmed.hasPrefix($0) }
    }

    public static func parse(_ text: String) throws -> PairingInvitation {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let used = acceptedPrefixes.first(where: { trimmed.hasPrefix($0) })
        else { throw PairingError.invalidInvitation }
        let json = Data(trimmed.dropFirst(used.count).utf8)
        guard let invitation = try? JSONDecoder().decode(PairingInvitation.self, from: json),
              !invitation.pairing_token.isEmpty
        else { throw PairingError.invalidInvitation }
        return invitation
    }

    public var expiresAtDate: Date? {
        let plain = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: expires_at) ?? plain.date(from: expires_at)
    }

    /// Direct LAN (`http://`) origins first, then published (`https://`) fallback; loopback never reaches a phone.
    public var candidateOrigins: [HostOrigin] {
        let parsed = reachability.compactMap { item -> (HostOrigin, Bool)? in
            guard let origin = try? HostOrigin.parse(item.origin),
                  !Self.isLoopback(origin.value)
            else { return nil }
            return (origin, item.isCloud(origin))
        }
        return parsed.filter { !$0.1 }.map(\.0) + parsed.filter(\.1).map(\.0)
    }

    /// The Host published no cloud origin, so only a phone on its LAN can reach it.
    public var offersOnlyLocalOrigins: Bool {
        !reachability.contains { item in
            (try? HostOrigin.parse(item.origin)).map(item.isCloud) ?? false
        }
    }

    /// Returns true when `origin` belongs to this invitation's target host (either listed in its
    /// `reachability` or targeting its `/t/<host_id>` relay path). Prevents a stale `initialOrigin`
    /// from another paired desktop from hijacking QR-code pairing for a new desktop.
    public func matches(origin: HostOrigin) -> Bool {
        if candidateOrigins.contains(origin) {
            return true
        }
        let cleanHostId = host_id.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanHostId.isEmpty, !cleanHostId.hasPrefix("host:") {
            if origin.value.hasSuffix("/t/\(cleanHostId)") {
                return true
            }
        }
        return false
    }

    private static func isLoopback(_ origin: String) -> Bool {
        guard let host = URLComponents(string: origin)?.host?.lowercased() else { return true }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
    }
}
