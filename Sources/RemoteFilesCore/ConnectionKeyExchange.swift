import Foundation

/// The key exchanges an open connection agreed: with its server, and with its jump host if it has one.
public struct ConnectionKeyExchange: Hashable, Sendable {
    /// SSH algorithm names, as the server and the jump host agreed them.
    public let destination: String
    public let jumpHost: String?

    public init(destination: String, jumpHost: String? = nil) {
        self.destination = destination; self.jumpHost = jumpHost
    }

    /// Whether every hop is post-quantum. A classical jump hop exposes only the outer tunnel: the server's own
    /// session inside it is encrypted end to end with its own key exchange.
    public var isPostQuantum: Bool {
        KeyExchangeAlgorithm.isPostQuantum(destination) && jumpHost.map(KeyExchangeAlgorithm.isPostQuantum) ?? true
    }
}

public extension ConnectionProfile {
    /// Whether installing a key on `host` and `port` keeps this connection's requirement: while the target is still
    /// its server. Servers are compared as trust compares them, so a change of case or spacing keeps it.
    func requiresPostQuantumKeyExchange(installingTo host: String, port: Int) -> Bool {
        requiresPostQuantumKeyExchange && HostEndpoint(host: host, port: port) == HostEndpoint(host: self.host, port: self.port)
    }
}

public enum KeyExchangeAlgorithm {
    /// The post-quantum hybrids the SSH stack implements, under every name it offers them by.
    public static let postQuantumNames: Set<String> = [
        "mlkem768x25519-sha256", "sntrup761x25519-sha512", "sntrup761x25519-sha512@openssh.com",
    ]

    public static func isPostQuantum(_ name: String) -> Bool { postQuantumNames.contains(name) }

    /// A readable name for an SSH key exchange algorithm, or the algorithm's own name for one not listed.
    public static func displayName(_ name: String) -> String {
        switch name {
        case "mlkem768x25519-sha256": return "ML-KEM-768 with X25519"
        case "sntrup761x25519-sha512", "sntrup761x25519-sha512@openssh.com": return "Streamlined NTRU Prime with X25519"
        case "curve25519-sha256", "curve25519-sha256@libssh.org": return "Curve25519"
        case "ecdh-sha2-nistp256": return "ECDH P-256"
        case "ecdh-sha2-nistp384": return "ECDH P-384"
        case "ecdh-sha2-nistp521": return "ECDH P-521"
        default: return name
        }
    }
}

/// Reports the key exchange of a connection that is open now.
public protocol KeyExchangeReporting: Sendable {
    /// Nil when that connection isn't open, or its key exchange wasn't recorded.
    func keyExchange(of connectionID: UUID) async -> ConnectionKeyExchange?
}

/// The latest key exchange agreed on one hop: the first, or the most recent re-key.
final class AgreedKeyExchange: @unchecked Sendable {
    private let lock = NSLock()
    private var name: String?
    var value: String? { lock.withLock { name } }
    func record(_ agreed: String) { lock.withLock { name = agreed } }
}
