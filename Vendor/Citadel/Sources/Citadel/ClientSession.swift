import NIO
@preconcurrency import NIOSSH
import Logging
import NIOConcurrencyHelpers

final class ClientHandshakeHandler: ChannelInboundHandler, Sendable {
    typealias InboundIn = Any

    private let promise: EventLoopPromise<Void>
    private let hasAuthenticated = NIOLockedValueBox(false)
    private let timeoutTask = NIOLockedValueBox<Scheduled<Void>?>(nil)
    let logger = Logger(label: "nl.orlandos.citadel.handshake")

    /// A future that will be fulfilled when the handshake is complete.
    public var authenticated: EventLoopFuture<Void> {
        promise.futureResult
    }

    init(eventLoop: EventLoop, loginTimeout: TimeAmount) {
        let promise = eventLoop.makePromise(of: Void.self)
        self.promise = promise

        let scheduled = eventLoop.scheduleTask(deadline: .now() + loginTimeout) {
            promise.fail(ChannelError.connectTimeout(loginTimeout))
        }
        self.timeoutTask.withLockedValue { $0 = scheduled }
    }

    private func cancelTimeout() {
        self.timeoutTask.withLockedValue { task in
            let current = task
            task = nil
            return current
        }?.cancel()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is UserAuthSuccessEvent {
            self.hasAuthenticated.withLockedValue { $0 = true }
            self.cancelTimeout()
            self.promise.succeed(())
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        self.cancelTimeout()
        self.promise.fail(error)
        // RemoteFiles: NIOSSHHandler reports a transport failure, such as a packet that does not
        // decrypt, and leaves the connection open. Before login the failed promise ends the
        // connection attempt, and the caller closes the socket. After login the promise is already
        // fulfilled, so the error went nowhere: requests never finished and the peer could keep
        // the connection buffering. No SSH connection continues past such an error, so close it.
        guard self.hasAuthenticated.withLockedValue({ $0 }) else { return }
        context.close(promise: nil)
    }

    func handlerAdded(context: ChannelHandlerContext) {
        // NIOSSHHandler consumes channelInactive rather than forwarding it. Observe
        // closure directly so a retained handshake cannot wait for the login timeout.
        let timeoutTask = self.timeoutTask
        context.channel.closeFuture.whenComplete { [promise] _ in
            timeoutTask.withLockedValue { task in
                let current = task
                task = nil
                return current
            }?.cancel()
            promise.fail(ChannelError.ioOnClosedChannel)
        }
    }
    
    deinit {
        struct Disconnected: Error {}
        self.cancelTimeout()
        self.promise.fail(Disconnected())
    }
}

public struct SSHClientSettings: Sendable {
    public var host: String
    public var port: Int
    public var authenticationMethod: @Sendable () -> SSHAuthenticationMethod
    public var hostKeyValidator: SSHHostKeyValidator
    public var protocolOptions: Set<SSHProtocolOption> = []
    public var group: EventLoopGroup = MultiThreadedEventLoopGroup.singleton
    public var connectTimeout: TimeAmount = .seconds(30)
    /// Called on the event loop as soon as the socket exists, before SSH negotiation.
    /// RemoteFiles uses this to close the underlying socket on cancellation.
    public var onChannelCreated: (@Sendable (Channel) -> Void)?
    /// Called on the event loop with the name of each key exchange agreed with the server.
    public var onKeyExchangeAgreed: (@Sendable (String) -> Void)?
    /// Offer only post-quantum hybrid key exchanges, so a server without one is refused.
    public var requiresPostQuantumKeyExchange = false

    public init(
        host: String,
        port: Int = 22,
        authenticationMethod: @Sendable @escaping () -> SSHAuthenticationMethod,
        hostKeyValidator: SSHHostKeyValidator
    ) {
        self.host = host
        self.port = port
        self.authenticationMethod = authenticationMethod
        self.hostKeyValidator = hostKeyValidator
    }
}

final class SSHClientSession: Sendable {
    let channel: Channel
    let sshHandler: NIOLoopBoundBox<NIOSSHHandler>
    
    init(channel: Channel, sshHandler: NIOSSHHandler) {
        self.channel = channel
        self.sshHandler = NIOLoopBoundBox(sshHandler, eventLoop: channel.eventLoop)
    }
    
    /// Creates a new SSH session on the given channel. This allows you to use an existing channel for the SSH session.
    /// - channel: The channel to use for the SSH session, could be an existing TCP socket or proxy connection.
    /// - settings: The settings to use for the SSH session.
    static func addHandlers(
        on channel: Channel,
        settings: SSHClientSettings
    ) -> EventLoopFuture<Void> {
        let handshakeHandler = ClientHandshakeHandler(
            eventLoop: channel.eventLoop,
            loginTimeout: settings.connectTimeout
        )
        var clientConfiguration = SSHClientConfiguration(
            userAuthDelegate: settings.authenticationMethod(),
            serverAuthDelegate: settings.hostKeyValidator
        )
        
        if settings.requiresPostQuantumKeyExchange { clientConfiguration.requirePostQuantumKeyExchange() }
        clientConfiguration.keyExchangeAgreed = settings.onKeyExchangeAgreed
        
        for option in settings.protocolOptions {
            option.apply(to: &clientConfiguration)
        }
        
        do {
            try channel.pipeline.syncOperations.addHandlers(
                NIOSSHHandler(
                    role: .client(clientConfiguration),
                    allocator: channel.allocator,
                    // RemoteFiles: refuses every channel the server opens. Without an initializer NIOSSH accepts them.
                    inboundChildChannelInitializer: { channel, _ in
                        channel.eventLoop.makeFailedFuture(CitadelError.unsupported)
                    }
                ),
                handshakeHandler
            )
            return channel.eventLoop.makeSucceededVoidFuture()
        } catch {
            return channel.eventLoop.makeFailedFuture(error)
        }
    }

    /// Creates a new SSH session on a new channel. This will connect to the given host and port.
    /// - settings: The settings to use for the SSH session.
    static func connect(
        settings: SSHClientSettings
    ) async throws -> SSHClientSession {
        let eventLoop = settings.group.any()
        let bootstrap = ClientBootstrap(group: eventLoop).channelInitializer { channel in
            settings.onChannelCreated?(channel)
            return Self.addHandlers(on: channel, settings: settings)
        }
        .connectTimeout(settings.connectTimeout)
//        .channelOption(ChannelOptions.autoRead, value: true)
        .channelOption(ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SO_REUSEADDR), value: 1)
        .channelOption(ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1)
        
        return try await bootstrap.connect(host: settings.host, port: settings.port).flatMap { channel in
            channel.pipeline.handler(type: ClientHandshakeHandler.self).flatMap { handshakeHandler in
                handshakeHandler.authenticated
            }.flatMap {
                channel.pipeline.handler(type: NIOSSHHandler.self)
            }.map { sshHandler in
                SSHClientSession(channel: channel, sshHandler: sshHandler)
            }
        }.get()
    }
}

public struct InvalidHostKey: Error, Equatable {}

/// A host key validator that can be used to validate an SSH host key. This can be used to validate the host key against a set of trusted keys, or to accept any key.
public struct SSHHostKeyValidator: NIOSSHClientServerAuthenticationDelegate, Sendable {
    private enum Method {
        case trustedKeys(Set<NIOSSHPublicKey>)
        case acceptAnything
        case custom(NIOSSHClientServerAuthenticationDelegate)
    }
    
    private let method: Method
    
    public func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        switch method {
        case .trustedKeys(let keys):
            if keys.contains(hostKey) {
                validationCompletePromise.succeed(())
            } else {
                validationCompletePromise.fail(InvalidHostKey())
            }
        case .acceptAnything:
            validationCompletePromise.succeed(())
        case .custom(let validator):
            validator.validateHostKey(hostKey: hostKey, validationCompletePromise: validationCompletePromise)
        }
    }
    
    /// Creates a new host key validator that will validate the host key against the given set of trusted keys. If the host key is not in the set, the validation will fail.
    /// - Parameter keys: The set of trusted keys.
    public static func trustedKeys(_ keys: Set<NIOSSHPublicKey>) -> SSHHostKeyValidator {
        SSHHostKeyValidator(method: .trustedKeys(keys))
    }
    
    /// Creates a new host key validator that will accept any host key. This is not recommended for production use.
    public static func acceptAnything() -> SSHHostKeyValidator {
        SSHHostKeyValidator(method: .acceptAnything)
    }
    
    /// Creates a new host key validator that will use the given custom validator. This can be used to implement custom host key validation logic.
    public static func custom(_ validator: NIOSSHClientServerAuthenticationDelegate) -> SSHHostKeyValidator {
        SSHHostKeyValidator(method: .custom(validator))
    }
}
