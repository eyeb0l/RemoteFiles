import NIO
import Crypto
import Logging
import NIOSSH

/// Represents an SSH connection.
public final class SSHClient {
    let session: SSHClientSession
    public let logger = Logger(label: "nl.orlandos.citadel.client")
    public var isConnected: Bool {
        session.channel.isActive
    }
    
    /// The event loop that this SSH connection is running on.
    public var eventLoop: EventLoop {
        session.channel.eventLoop
    }
    
    init(session: SSHClientSession) {
        self.session = session
    }

    /// Connects to an SSH server.
    /// - settings: The settings to use for the connection.
    /// - Returns: An SSH client.
    public static func connect(
        to settings: SSHClientSettings
    ) async throws -> SSHClient {
        return SSHClient(session: try await SSHClientSession.connect(settings: settings))
    }

    public func jump(to settings: SSHClientSettings) async throws -> SSHClient {
        let originatorAddress = try SocketAddress(ipAddress: "127.0.0.1", port: 0)
        let channel = try await self.createDirectTCPIPChannel(
            using: SSHChannelType.DirectTCPIP(
                targetHost: settings.host,
                targetPort: settings.port,
                originatorAddress: originatorAddress
            )
        ) { channel in
            settings.onChannelCreated?(channel)
            return SSHClientSession.addHandlers(
                on: channel,
                settings: settings
            )
        }
        
        let sshHandler = try await channel.pipeline.handler(type: NIOSSHHandler.self).get()
        let handshakeHandler = try await channel.pipeline.handler(type: ClientHandshakeHandler.self).get()
        let session = try await handshakeHandler.authenticated.map {
            SSHClientSession(channel: channel, sshHandler: sshHandler)
        }.get()

        return SSHClient(session: session)
    }
    
    public func close() async throws {
        try await self.session.channel.close()
    }
}
