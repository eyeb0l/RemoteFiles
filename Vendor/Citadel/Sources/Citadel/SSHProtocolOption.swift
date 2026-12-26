import NIO
import Logging
@preconcurrency import NIOSSH
import NIOConcurrencyHelpers

final class CloseErrorHandler: ChannelInboundHandler {
    typealias InboundIn = Any
    let logger: Logger
    
    init(logger: Logger) {
        self.logger = logger
    }
    
    func errorCaught(context: ChannelHandlerContext, error: Error) {
        logger.error("SSH Server Error: \(error)")
        context.close(promise: nil)
    }
}

/// A set of options that can be applied to the SSH protocol.
public struct SSHProtocolOption: Hashable, Sendable {
    internal enum Value: Hashable {
        case maximumPacketSize(Int)
    }
    
    internal let value: Value
    
    /// The maximum packet size that can be sent over the SSH connection.
    public static func maximumPacketSize(_ size: Int) -> Self {
        return .init(value: .maximumPacketSize(size))
    }
    
    func apply(to client: inout SSHClientConfiguration) {
        switch value {
        case .maximumPacketSize(let size):
            client.maximumPacketSize = size
        }
    }
}
