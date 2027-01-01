import NIO
import NIOSSH
import Crypto
import Foundation

/// Represents an authentication method.
public final class SSHAuthenticationMethod: NIOSSHClientUserAuthenticationDelegate {
    private var customDelegate: NIOSSHClientUserAuthenticationDelegate?
    private var offers: [(String, NIOSSHUserAuthenticationOffer.Offer)] = []
    private let passwordOfferLock = NSLock()
    private var passwordOffered = false

    public typealias ChallengeHandler = @Sendable (NIOSSHKeyboardChallenge) async throws -> [String]
    public typealias PasswordProvider = @Sendable () async throws -> String
    private enum Stage { case initial, discovering, key, password, interactive }
    private var stage = Stage.initial
    private var sessionUsername: String?
    private var passwordProvider: PasswordProvider?
    private var challengeHandler: ChallengeHandler?
    private var notice: String?

    /// Discover the server's methods before asking for a password. If only PAM is
    /// available, use its actual prompts. Never submit a password as an arbitrary response.
    public static func sessionPassword(username: String, password: @escaping PasswordProvider,
                                       respond: @escaping ChallengeHandler) -> SSHAuthenticationMethod {
        let method = keyboardInteractive(username: username, respond: respond)
        method.passwordProvider = password
        return method
    }

    public static func keyboardInteractive(username: String, respond: @escaping ChallengeHandler) -> SSHAuthenticationMethod {
        let method = SSHAuthenticationMethod(username: username, offer: .none)
        method.sessionUsername = username
        method.challengeHandler = respond
        return method
    }

    /// Preserve key algorithm fallback until the first factor succeeds.
    public func withSecondFactor(username: String, respond: @escaping ChallengeHandler) -> SSHAuthenticationMethod {
        sessionUsername = username
        challengeHandler = respond
        stage = .key
        return self
    }

    public var acceptsAuthenticationSuccess: Bool {
        customDelegate?.acceptsAuthenticationSuccess ?? (stage != .discovering)
    }

    public func respond(to challenge: NIOSSHKeyboardChallenge, promise: EventLoopPromise<[String]>) {
        if let customDelegate { return customDelegate.respond(to: challenge, promise: promise) }
        guard stage == .interactive, let handler = challengeHandler else {
            return promise.fail(SSHClientError.allAuthenticationOptionsFailed)
        }
        if challenge.prompts.isEmpty {
            // Acknowledge banners without constructing an empty input form. Carry
            // at most one notice into the next round, even for repeated banners.
            notice = [challenge.name, challenge.instruction].filter { !$0.isEmpty }.joined(separator: " ")
            return promise.succeed([])
        }
        let round = NIOSSHKeyboardChallenge(name: challenge.name,
            instruction: [notice, challenge.instruction].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " "),
            language: challenge.language, prompts: challenge.prompts)
        notice = nil
        promise.completeWithTask { try await handler(round) }
    }

    public func nextAuthenticationType(availableMethods methods: NIOSSHAvailableUserAuthenticationMethods,
                                       partialSuccess: Bool, nextChallengePromise promise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        if let customDelegate {
            return customDelegate.nextAuthenticationType(availableMethods: methods, partialSuccess: partialSuccess,
                                                         nextChallengePromise: promise)
        }
        guard let username = sessionUsername else {
            return offerNext(availableMethods: methods, nextChallengePromise: promise)
        }
        switch stage {
        case .initial:
            stage = .discovering
            return promise.succeed(.init(username: username, serviceName: "", offer: .none))
        case .discovering:
            if let provide = passwordProvider, methods.contains(.password) {
                stage = .password
                promise.completeWithTask {
                    let password = try await provide()
                    return .init(username: username, serviceName: "", offer: .password(.init(password: password)))
                }
                return
            }
            guard methods.contains(.keyboardInteractive) else {
                return promise.fail(passwordProvider == nil ? SessionAuthenticationError.interactiveUnavailable
                                                           : SessionAuthenticationError.passwordUnavailable)
            }
        case .key where !partialSuccess:
            return offerNext(availableMethods: methods, nextChallengePromise: promise)
        case .key, .password:
            guard partialSuccess, methods.contains(.keyboardInteractive) else {
                return promise.fail(SSHClientError.allAuthenticationOptionsFailed)
            }
        case .interactive:
            return promise.fail(SSHClientError.allAuthenticationOptionsFailed)
        }
        stage = .interactive
        promise.succeed(.init(username: username, serviceName: "", offer: .keyboardInteractive))
    }

    /// Allows password-only callers to reject a server accepting the discovery `none` offer.
    public var hasOfferedPassword: Bool {
        passwordOfferLock.lock(); defer { passwordOfferLock.unlock() }
        return passwordOffered
    }
    
    internal init(
        username: String,
        offer: NIOSSHUserAuthenticationOffer.Offer,
        discoverMethods: Bool = false
    ) {
        if discoverMethods { offers.append((username, .none)) }
        offers.append((username, offer))
    }
    
    internal init(
        custom: NIOSSHClientUserAuthenticationDelegate
    ) {
        self.customDelegate = custom
    }
    
    /// Offers SHA-512 first, then SHA-256. Never offers SHA-1 for this identity.
    public static func rsaSHA2(username: String, privateKey: RSASHA2PrivateKey) -> SSHAuthenticationMethod {
        SSHAuthenticationMethod(username: username, keys: [NIOSSHPrivateKey(custom: privateKey), NIOSSHPrivateKey(custom: privateKey.usingSHA256)])
    }

    private init(username: String, keys: [NIOSSHPrivateKey]) {
        offers = keys.map { (username, .privateKey(.init(privateKey: $0))) }
    }

    /// Creates a password based authentication method.
    /// - Parameters:
    ///  - username: The username to authenticate with.
    /// - password: The password to authenticate with.
    /// Set `discoverMethods` to request the server's supported methods before offering a password.
    public static func passwordBased(username: String, password: String, discoverMethods: Bool = false) -> SSHAuthenticationMethod {
        return SSHAuthenticationMethod(username: username, offer: .password(.init(password: password)), discoverMethods: discoverMethods)
    }
    
    public static func ed25519(username: String, privateKey: Curve25519.Signing.PrivateKey) -> SSHAuthenticationMethod {
        return SSHAuthenticationMethod(username: username, offer: .privateKey(.init(privateKey: .init(ed25519Key: privateKey))))
    }
    
    /// Creates a public key based authentication method.
    /// - Parameters: 
    /// - username: The username to authenticate with.
    /// - privateKey: The private key to authenticate with.
    public static func p256(username: String, privateKey: P256.Signing.PrivateKey) -> SSHAuthenticationMethod {
        return SSHAuthenticationMethod(username: username, offer: .privateKey(.init(privateKey: .init(p256Key: privateKey))))
    }
    
    /// Creates a public key based authentication method.
    /// - Parameters: 
    /// - username: The username to authenticate with.
    /// - privateKey: The private key to authenticate with.
    public static func p384(username: String, privateKey: P384.Signing.PrivateKey) -> SSHAuthenticationMethod {
        return SSHAuthenticationMethod(username: username, offer: .privateKey(.init(privateKey: .init(p384Key: privateKey))))
    }
    
    /// Creates a public key based authentication method.
    /// - Parameters: 
    /// - username: The username to authenticate with.
    /// - privateKey: The private key to authenticate with.
    public static func p521(username: String, privateKey: P521.Signing.PrivateKey) -> SSHAuthenticationMethod {
        return SSHAuthenticationMethod(username: username, offer: .privateKey(.init(privateKey: .init(p521Key: privateKey))))
    }
    
    /// Any key NIOSSH can sign with, such as one held in the Secure Enclave.
    public static func privateKey(username: String, privateKey: NIOSSHPrivateKey) -> SSHAuthenticationMethod {
        SSHAuthenticationMethod(username: username, keys: [privateKey])
    }

    public static func custom(_ auth: NIOSSHClientUserAuthenticationDelegate) -> SSHAuthenticationMethod {
        return SSHAuthenticationMethod(custom: auth)
    }
    
    public func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        nextAuthenticationType(availableMethods: availableMethods, partialSuccess: false, nextChallengePromise: nextChallengePromise)
    }

    private func offerNext(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        guard !offers.isEmpty else { return nextChallengePromise.fail(SSHClientError.allAuthenticationOptionsFailed) }
        let (username, offer) = offers.removeFirst()
        switch offer {
        case .password:
            guard availableMethods.contains(.password) else { return nextChallengePromise.fail(SSHClientError.unsupportedPasswordAuthentication) }
            passwordOfferLock.lock(); passwordOffered = true; passwordOfferLock.unlock()
        case .hostBased:
            guard availableMethods.contains(.hostBased) else { return nextChallengePromise.fail(SSHClientError.unsupportedHostBasedAuthentication) }
        case .privateKey:
            guard availableMethods.contains(.publicKey) else { return nextChallengePromise.fail(SSHClientError.unsupportedPrivateKeyAuthentication) }
        case .keyboardInteractive:
            guard availableMethods.contains(.keyboardInteractive) else { return nextChallengePromise.fail(SessionAuthenticationError.interactiveUnavailable) }
        case .none:
            break
        }
        nextChallengePromise.succeed(.init(username: username, serviceName: "", offer: offer))
    }
}

public enum SessionAuthenticationError: Error {
    case passwordUnavailable, interactiveUnavailable
}
