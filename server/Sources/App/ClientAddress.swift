import Hummingbird
import NIOCore

/// Request context that carries the connection's peer address.
///
/// Hummingbird's `BasicRequestContext` does not expose where the request
/// actually came from, but the client-IP rule in docs/spec.md §4 needs it:
/// `X-Forwarded-For` may only be trusted when the connection itself comes
/// from Caddy. The peer address is captured from the channel here, in the
/// context's initializer.
struct AppRequestContext: RequestContext {
    var coreContext: CoreRequestContextStorage
    /// The IP address of the direct connection peer, without the port.
    /// Nil for in-process test requests, which have no real channel peer.
    let peerAddress: String?

    init(source: ApplicationRequestContextSource) {
        self.coreContext = .init(source: source)
        self.peerAddress = source.channel.remoteAddress?.ipAddress
    }
}

/// Client address resolution (docs/spec.md §4, docs/design/security.md).
enum ClientAddress {
    /// Resolves the client IP for rate limiting, audit logs, login
    /// notifications and install records.
    ///
    /// `X-Forwarded-For` is adopted (its first value) only when the direct
    /// peer is a trusted proxy peer. In the production compose file the
    /// API port is only `expose`d, never published, and Caddy is the only
    /// other container on the network, so a loopback/private peer is
    /// Caddy in practice — while a public peer can never be Caddy and its
    /// `X-Forwarded-For` header is attacker-controlled. In every other
    /// case the peer address itself is the client address. "unknown" is
    /// returned only when there is no peer at all (in-process tests).
    static func resolve(peerAddress: String?, forwardedFor: String?) -> String {
        if let peerAddress, isTrustedProxyPeer(peerAddress), let forwardedFor {
            let first =
                forwardedFor.split(separator: ",").first?
                .trimmingCharacters(in: .whitespaces) ?? ""
            if !first.isEmpty {
                return first
            }
        }
        return peerAddress ?? "unknown"
    }

    /// Whether a direct peer may speak for other clients: loopback,
    /// RFC 1918 private, link-local and IPv6 unique-local addresses.
    static func isTrustedProxyPeer(_ ip: String) -> Bool {
        if ip == "::1" { return true }
        let lower = ip.lowercased()
        if lower.hasPrefix("fe8") || lower.hasPrefix("fe9")
            || lower.hasPrefix("fea") || lower.hasPrefix("feb")
        {
            return true // fe80::/10 link-local
        }
        if lower.hasPrefix("fc") || lower.hasPrefix("fd") {
            return true // fc00::/7 unique local
        }
        let parts = ip.split(separator: ".")
        guard parts.count == 4, let first = Int(parts[0]), let second = Int(parts[1]),
            parts.allSatisfy({ Int($0) != nil && (0...255).contains(Int($0)!) })
        else { return false }
        if first == 127 || first == 10 { return true }
        if first == 172, (16...31).contains(second) { return true }
        if first == 192, second == 168 { return true }
        if first == 169, second == 254 { return true }
        return false
    }
}
