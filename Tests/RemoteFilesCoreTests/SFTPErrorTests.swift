import XCTest
import NIOCore
import NIOPosix
@testable import NIOSSH
@testable import Citadel
@testable import RemoteFilesCore

final class SFTPErrorTests: XCTestCase {
    private let profile = ConnectionProfile(name: "Files", host: "files.invalid", username: "test", identityID: UUID())

    func testListingFailureKeepsSignInAndOffersHomeOnlyForAnotherPath() {
        for (cause, reason) in [(RemoteFileError.permissionDenied, "Permission denied."), (.notFound, "Folder not found."),
                                (.timedOut, "timed out"), (.operationFailed("sign in again"), "could not complete"),
                                (.authenticationFailed, "could not complete")] {
            let failure = FolderListingFailure(profile: profile, path: "/projects", stage: .listingDirectory, underlying: cause)
            XCTAssertTrue(failure.localizedDescription.hasPrefix("Signed in to Files. Could not list /projects: "))
            XCTAssertTrue(failure.localizedDescription.contains(reason))
            XCTAssertTrue(failure.canOpenHome)
            XCTAssertFalse(failure.localizedDescription.contains("authentication"))
            XCTAssertFalse(failure.localizedDescription.contains("sign in again"))
        }
        for path in ["", ".", "./", "~", "~/"] {
            XCTAssertFalse(FolderListingFailure(profile: profile, path: path, stage: .listingDirectory,
                                                underlying: RemoteFileError.timedOut).canOpenHome)
        }
        for stage in [ConnectionStage.connecting, .hostKeyVerification, .authenticating] {
            let failure = FolderListingFailure(profile: profile, path: "/projects", stage: stage, underlying: RemoteFileError.timedOut)
            XCTAssertFalse(failure.canOpenHome)
            XCTAssertFalse(failure.localizedDescription.contains("Signed in"))
        }
    }

    func testListingDiagnosticsIncludeOnlyConnectionFieldsAndControlledErrorSummaries() {
        var server = profile
        server.username = "destination-account"
        server.jumpHost = JumpHost(host: "2001:db8::2", port: 2200, username: "relay-account", identityID: UUID())
        let secret = "password=hunter2 passphrase=secret -----BEGIN OPENSSH PRIVATE KEY-----"
        let failure = FolderListingFailure(profile: server, path: "~/Projects", stage: .listingDirectory,
            underlying: RemoteFileError.operationFailed(secret), destinationKEX: "curve25519-sha256", jumpKEX: "mlkem768x25519-sha256")
        XCTAssertEqual(failure.diagnostics, """
        Host: files.invalid:22
        Jump host: [2001:db8::2]:2200
        Requested path: home-relative
        Stage: listingDirectory
        KEX: curve25519-sha256
        Jump KEX: mlkem768x25519-sha256
        Error: The server could not complete the request.
        """)
        XCTAssertFalse(failure.localizedDescription.contains(secret))
        server.name = "Server\nError: forged"
        server.host = "sftp://name:hunter2@host"
        server.jumpHost = nil
        for error: Error in [IdentityError.unsupportedFormat(secret), RemoteFileError.unavailable(secret),
                             RemoteFileError.securityFailure(secret), NSError(domain: secret, code: 1)] {
            let failure = FolderListingFailure(profile: server, path: "/passphrase=secret", stage: .connecting,
                                               underlying: error)
            let text = failure.diagnostics
            XCTAssertFalse(failure.localizedDescription.contains("hunter2"))
            XCTAssertEqual(text.split(separator: "\n").count, 4)
            XCTAssertTrue(text.hasPrefix("Host: [redacted]\nRequested path: absolute\nStage: connecting\n"))
            for privateValue in ["forged", "hunter2", "secret", "PRIVATE KEY", "destination-account", "KEX:", "Jump host:"] {
                XCTAssertFalse(text.contains(privateValue))
            }
        }
    }

    func testDiagnosticsNeverCopyFreeTextEvenWithoutRecognisableSecretMarkers() {
        var server = profile
        server.name = "api_key=arbitraryValue"
        server.startingDirectory = "/private/anything"
        let paths = [("", "home"), ("~", "home"), ("~/api_key=arbitraryValue", "home-relative"),
                     ("/private/anything", "absolute"), ("opaqueCredential", "relative")]
        for (path, shape) in paths {
            let failure = FolderListingFailure(profile: server, path: path, stage: .listingDirectory,
                underlying: RemoteFileError.operationFailed("api_key=opaqueCredential"),
                destinationKEX: "arbitraryValue", jumpKEX: "curve25519-sha256\nforged")
            XCTAssertEqual(failure.diagnostics, """
            Host: files.invalid:22
            Requested path: \(shape)
            Stage: listingDirectory
            Error: The server could not complete the request.
            """)
        }
        server.port = 0
        server.jumpHost = JumpHost(host: "user:credential@jump.invalid", username: "jump", identityID: UUID())
        let invalid = FolderListingFailure(profile: server, path: "~", stage: .connecting, underlying: RemoteFileError.timedOut)
        XCTAssertTrue(invalid.diagnostics.hasPrefix("Host: [redacted]\nJump host: [redacted]\n"))
    }

    private func status(_ code: SFTPStatusCode) -> SFTPMessage.Status {
        .init(requestId: 1, errorCode: code, message: "raw server diagnostic", languageTag: "")
    }

    func testFileFailuresAreReadableAndNeverPermitCachedPlayback() throws {
        let codes: [SFTPStatusCode] = [.failure, .unsupportedOperation, .badMessage, .eof, .unknown(42), .noSuchFile, .permissionDenied]
        var failures: [Error] = [SFTPError.invalidResponse, SFTPError.invalidPacketLength(4), SFTPError.unknownMessage,
            SFTPError.fileHandleInvalid, SFTPError.unsupportedVersion(.v3), SFTPError.directoryListingEntryLimitExceeded(20)]
        for code in codes { failures += [status(code), SFTPError.errorStatus(status(code))] }
        for error in failures {
            let mapped = try XCTUnwrap(SFTPRemoteFileService.mapped(error) as? RemoteFileError)
            XCTAssertFalse(mapped.localizedDescription.contains("raw server diagnostic"))
            XCTAssertFalse(mapped.localizedDescription.isEmpty)
            XCTAssertFalse(SFTPRemoteFileService.isTransportFailure(error))
            XCTAssertFalse(SFTPRemoteFileService.isTransportFailure(mapped))
        }
        guard case RemoteFileError.permissionDenied = SFTPRemoteFileService.mapped(status(.permissionDenied)),
              case RemoteFileError.notFound = SFTPRemoteFileService.mapped(status(.noSuchFile)),
              case RemoteFileError.listingTooLarge = SFTPRemoteFileService.mapped(SFTPError.directoryListingMetadataLimitExceeded(1))
        else { return XCTFail("Lost the specific reason for a refusal") }
    }

    func testSocketAndChannelFailuresAreMappedBothDuringLoginAndWhileReading() throws {
        let ended: [Error] = [ChannelError.eof, ChannelError.ioOnClosedChannel, NIOSSHError.tcpShutdown,
            SFTPError.connectionClosed, SFTPError.errorStatus(status(.connectionLost)), status(.noConnection)]
            + [ECONNRESET, EPIPE, ENOTCONN, ECONNABORTED, ENETRESET, ESHUTDOWN].map { IOError(errnoCode: $0, reason: "fixture") }
        let timeouts: [Error] = [SFTPError.missingResponse, ChannelError.connectTimeout(.seconds(17)), IOError(errnoCode: ETIMEDOUT, reason: "fixture")]
        let refused: [Error] = [ChannelError.connectPending, CitadelError.channelFailure, CitadelError.channelCreationFailed,
            SSHClientError.channelCreationFailed, NIOSSHError.channelSetupRejected(reasonCode: 1, reason: "fixture")]
            + [ENETUNREACH, EHOSTUNREACH, ENETDOWN, EHOSTDOWN, EADDRNOTAVAIL, ECONNREFUSED].map { IOError(errnoCode: $0, reason: "fixture") }
        for (errors, expected) in [(ended, RemoteFileError.connectionEnded), (timeouts, .timedOut), (refused, .unavailable(""))] {
            for error in errors {
                XCTAssertTrue(SFTPRemoteFileService.endsConnection(error), String(describing: error))
                for result in [SFTPRemoteFileService.mapped(error), SFTPRemoteFileService.connectionFailure(error, profile: profile)] {
                    XCTAssertTrue(SFTPRemoteFileService.isTransportFailure(result))
                    switch (expected, try XCTUnwrap(result as? RemoteFileError)) {
                    case (.connectionEnded, .connectionEnded), (.timedOut, .timedOut): break
                    case (.unavailable, .unavailable(let text)):
                        XCTAssertFalse(text.isEmpty)
                        XCTAssertFalse(text.contains("jump host"))
                    default: XCTFail("Unexpected mapping for \(error): \(result)")
                    }
                }
            }
        }
    }

    func testTrustAndAuthenticationFailuresAreNeverConnectivityFailures() {
        var strict = profile
        strict.requiresPostQuantumKeyExchange = true
        let errors: [Error] = [HostTrustError.invalidKey, IdentityError.missingSecret, RemoteDocumentLinkError.outsideConnection,
            RemoteResourceError.outsideDocument, CitadelError.unauthorized, CitadelError.invalidMac,
            NIOSSHError.noCommonKeyExchangeAlgorithm, NIOSSHError.invalidUserAuthSignature, NIOSSHError.invalidPacketFormat,
            SSHClientError.allAuthenticationOptionsFailed,
            IOError(errnoCode: EACCES, reason: "fixture"), ChannelError.writeMessageTooLarge]
        for error in errors {
            XCTAssertFalse(SFTPRemoteFileService.isTransportFailure(error))
            let result = SFTPRemoteFileService.connectionFailure(error, profile: strict)
            XCTAssertFalse(SFTPRemoteFileService.isTransportFailure(result), String(describing: result))
        }
        // Unrecognised IOError/ChannelError still map to readable non-transport errors rather than leaking raw NIO text.
        for local in [IOError(errnoCode: EACCES, reason: "raw-io-leak") as Error, ChannelError.writeMessageTooLarge] {
            guard case RemoteFileError.operationFailed(let message) = SFTPRemoteFileService.mapped(local) else {
                return XCTFail("Expected readable operationFailed for \(local)")
            }
            XCTAssertFalse(message.contains("raw-io-leak"))
            XCTAssertFalse(SFTPRemoteFileService.isTransportFailure(RemoteFileError.operationFailed(message)))
        }
        // Protocol errors stay securityFailure (fail-closed) but do not claim host verification failed.
        guard case RemoteFileError.securityFailure(let protocolMessage) = SFTPRemoteFileService.mapped(NIOSSHError.invalidPacketFormat) else {
            return XCTFail("Expected securityFailure for protocol error")
        }
        XCTAssertTrue(protocolMessage.contains("protocol"), protocolMessage)
        guard case RemoteFileError.securityFailure(let verifyMessage) = SFTPRemoteFileService.mapped(NIOSSHError.invalidUserAuthSignature) else {
            return XCTFail("Expected securityFailure for signature verification error")
        }
        XCTAssertTrue(verifyMessage.contains("verified"), verifyMessage)
        let refusal = SFTPRemoteFileService.connectionFailure(NIOSSHError.noCommonKeyExchangeAlgorithm, profile: strict)
        XCTAssertEqual(refusal.localizedDescription, SFTPRemoteFileService.noPostQuantumKeyExchange(jumpHost: false))
    }

    func testMissingSavedIdentityNeverPermitsCachedPlayback() async throws {
        let library = try MetadataStore(fileURL: temporaryURL())
        do {
            _ = try await library.identity(id: try XCTUnwrap(profile.identityID))
            XCTFail("A deleted identity cannot be used")
        } catch RemoteFileError.securityFailure(let message) {
            XCTAssertFalse(SFTPRemoteFileService.isTransportFailure(RemoteFileError.securityFailure(message)))
        }
        let service = SFTPRemoteFileService(identityStore: IdentityStore(), trustStore: try HostTrustStore(fileURL: temporaryURL()),
                                            metadataStore: library)
        do {
            _ = try await service.browseDirectory(profile: profile, path: "/projects", partial: nil)
            XCTFail("A missing identity must fail before connecting")
        } catch let failure as FolderListingFailure {
            XCTAssertEqual(failure.stage, .authenticating)
            XCTAssertFalse(failure.canOpenHome)
            guard case RemoteFileError.securityFailure = failure.underlying else { return XCTFail("Lost the security failure") }
        }
        let connections = await service.metrics().connections
        XCTAssertEqual(connections, 0)
    }

    func testSilentSSHPeerUsesConfiguredLoginTimeout() async throws {
        let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { $0.eventLoop.makeSucceededVoidFuture() }
            .bind(host: "127.0.0.1", port: 0).get()
        defer { listener.close(promise: nil) }
        let control = SocketControl()
        defer { control.close() }
        var settings = SSHClientSettings(host: "127.0.0.1", port: try XCTUnwrap(listener.localAddress?.port),
            authenticationMethod: { .passwordBased(username: "fixture", password: "unused") }, hostKeyValidator: .trustedKeys([]))
        settings.connectTimeout = .milliseconds(250)
        settings.onChannelCreated = { control.install($0) }
        do {
            _ = try await SSHClient.connect(to: settings)
            XCTFail("A silent peer cannot authenticate")
        } catch ChannelError.connectTimeout(let timeout) {
            XCTAssertEqual(timeout, settings.connectTimeout)
        }
    }
}
