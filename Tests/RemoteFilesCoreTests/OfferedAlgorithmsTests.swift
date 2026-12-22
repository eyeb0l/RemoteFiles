import XCTest
import Foundation
import Crypto
import NIOCore
import NIOPosix
import NIOSSH
@testable import RemoteFilesCore

/// What the app offers a server before any key is agreed, read from its first key-exchange packet.
///
/// AES-GCM remains required on every connection, including peers without strict key exchange.
final class OfferedAlgorithmsTests: XCTestCase {
    private static let ciphers = ["aes256-gcm@openssh.com", "aes128-gcm@openssh.com"]
    private static let strictMarkers = ["kex-strict-c", "kex-strict-c-v00@openssh.com"]

    func testBrowsingOffersOnlyAESGCM() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("offered-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let identities = IdentityStore(secretStore: OfferSecrets())
        let metadata = try MetadataStore(fileURL: folder.appendingPathComponent("metadata.json"))
        let trust = try HostTrustStore(fileURL: folder.appendingPathComponent("trust.json"))
        let identity = try await identities.generate(name: "Offer")
        let service = SFTPRemoteFileService(identityStore: identities, trustStore: trust, metadataStore: metadata, timeoutSeconds: 60)
        addTeardownBlock { await service.disconnect() }
        let offer = try await capture { port in
            let profile = ConnectionProfile(name: "Offer", host: "127.0.0.1", port: port, username: "offer",
                                            identityID: identity.id, startingDirectory: "/")
            var saved = AppMetadata(); saved.identities = [identity]; saved.connections = [profile]
            try await metadata.save(saved)
            _ = try? await service.listDirectory(profile: profile, path: "/")
        }
        assertPinned(offer)
    }

    /// A connection that requires a post-quantum key exchange offers nothing else, so no classical one can be agreed.
    func testRequiringPostQuantumOffersOnlyTheHybrids() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("offered-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let identities = IdentityStore(secretStore: OfferSecrets())
        let metadata = try MetadataStore(fileURL: folder.appendingPathComponent("metadata.json"))
        let trust = try HostTrustStore(fileURL: folder.appendingPathComponent("trust.json"))
        let identity = try await identities.generate(name: "Offer")
        let service = SFTPRemoteFileService(identityStore: identities, trustStore: trust, metadataStore: metadata, timeoutSeconds: 60)
        addTeardownBlock { await service.disconnect() }
        let offer = try await capture { port in
            let profile = ConnectionProfile(name: "Offer", host: "127.0.0.1", port: port, username: "offer",
                                            identityID: identity.id, startingDirectory: "/", requiresPostQuantumKeyExchange: true)
            var saved = AppMetadata(); saved.identities = [identity]; saved.connections = [profile]
            try await metadata.save(saved)
            _ = try? await service.listDirectory(profile: profile, path: "/")
        }
        let methods = Array(offer.keyExchange.dropLast(Self.strictMarkers.count))
        XCTAssertEqual(methods, ["mlkem768x25519-sha256", "sntrup761x25519-sha512", "sntrup761x25519-sha512@openssh.com"])
        XCTAssertEqual(Set(methods), KeyExchangeAlgorithm.postQuantumNames, "The app's list of hybrids matches what the SSH stack offers")
        XCTAssertEqual(Array(offer.keyExchange.suffix(Self.strictMarkers.count)), Self.strictMarkers)
        XCTAssertEqual(offer.ciphersToServer, Self.ciphers)
        XCTAssertEqual(offer.ciphersToClient, Self.ciphers)
    }

    func testPublicKeyInstallationOffersOnlyAESGCM() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("offered-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let trust = try HostTrustStore(fileURL: folder.appendingPathComponent("trust.json"))
        let identity = try await IdentityStore(secretStore: OfferSecrets()).generate(name: "Offer")
        let installer = SSHPublicKeyInstaller(trust: trust, timeoutSeconds: 60)
        let offer = try await capture { port in
            let request = try PublicKeyInstallationRequest(host: "127.0.0.1", port: port, username: "offer", identity: identity)
            _ = try? await installer.install(request, password: "offer")
        }
        assertPinned(offer)
    }

    /// A composite user identity is a way to sign in, not something the app accepts from a server. Offering
    /// one, and signing with it, leaves what every later connection in the process proposes exactly as it was.
    func testACompositeIdentityChangesNothingTheAppOffersBeforeDuringOrAfterItsUse() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("offered-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let identities = IdentityStore(secretStore: OfferSecrets(), experimentalCompositeIdentities: true)
        let metadata = try MetadataStore(fileURL: folder.appendingPathComponent("metadata.json"))
        let trust = try HostTrustStore(fileURL: folder.appendingPathComponent("trust.json"))
        let ordinary = try await identities.generate(name: "Ordinary")
        let composite = try await identities.importKey(name: "Composite", openSSH: CompositeIdentityFixture().text())
        XCTAssertEqual(composite.algorithm, "ssh-mldsa44-ed25519")

        func offer(_ identity: IdentityMetadata, requiring: Bool = false) async throws -> KeyExchangeOffer {
            let service = SFTPRemoteFileService(identityStore: identities, trustStore: trust, metadataStore: metadata, timeoutSeconds: 60)
            addTeardownBlock { await service.disconnect() }
            return try await capture { port in
                let profile = ConnectionProfile(name: "Offer", host: "127.0.0.1", port: port, username: "offer", identityID: identity.id,
                                                startingDirectory: "/", requiresPostQuantumKeyExchange: requiring)
                var saved = AppMetadata(); saved.identities = [ordinary, composite]; saved.connections = [profile]
                try await metadata.save(saved)
                _ = try? await service.listDirectory(profile: profile, path: "/")
            }
        }

        let before = try await offer(ordinary), requiredBefore = try await offer(ordinary, requiring: true)
        let during = try await offer(composite), requiredDuring = try await offer(composite, requiring: true)
        // The key is used, not just selected: it signs as it would for a server.
        let key = try await identities.unlock(composite)
        let signature = try key.nioPrivateKey.sign(digest: SHA256.hash(data: Data("offer".utf8)))
        XCTAssertTrue(key.nioPrivateKey.publicKey.isValidSignature(signature, for: SHA256.hash(data: Data("offer".utf8))))
        let after = try await offer(ordinary), requiredAfter = try await offer(ordinary, requiring: true)

        assertPinned(before); assertPinned(during); assertPinned(after)
        XCTAssertEqual(during, before); XCTAssertEqual(after, before)
        XCTAssertEqual(requiredDuring, requiredBefore); XCTAssertEqual(requiredAfter, requiredBefore)
        XCTAssertEqual(requiredBefore.keyExchange,
                       ["mlkem768x25519-sha256", "sntrup761x25519-sha512", "sntrup761x25519-sha512@openssh.com"] + Self.strictMarkers)
        for value in [before, during, after, requiredBefore, requiredDuring, requiredAfter] {
            XCTAssertFalse(value.hostKeys.contains { $0.contains("mldsa") }, "A user identity never widens the host keys the app accepts")
        }
    }

    private func assertPinned(_ offer: KeyExchangeOffer, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(offer.ciphersToServer, Self.ciphers, file: file, line: line)
        XCTAssertEqual(offer.ciphersToClient, Self.ciphers, file: file, line: line)
        XCTAssertEqual(offer.keyExchange, [
            "mlkem768x25519-sha256", "sntrup761x25519-sha512", "sntrup761x25519-sha512@openssh.com",
            "ecdh-sha2-nistp384", "ecdh-sha2-nistp256", "ecdh-sha2-nistp521",
            "curve25519-sha256", "curve25519-sha256@libssh.org",
        ] + Self.strictMarkers, file: file, line: line)
        XCTAssertEqual(offer.hostKeys, ["ssh-ed25519", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp521"],
                       "No SHA-1 RSA host keys", file: file, line: line)
    }

    private func capture(_ connect: (Int) async throws -> Void) async throws -> KeyExchangeOffer {
        try await captureKeyExchangeOffer(connect)
    }
}

extension XCTestCase {
    /// Runs `connect` against a listener that greets like an SSH server, reads the client's first
    /// packet and hangs up. The client's connection fails; what it offered first is the result.
    func captureKeyExchangeOffer(_ connect: (Int) async throws -> Void) async throws -> KeyExchangeOffer {
        let captured = CapturedOffer()
        let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHandler(OfferReader(captured)) }
            }.bind(host: "127.0.0.1", port: 0).get()
        addTeardownBlock { try? await listener.close() }
        try await connect(try XCTUnwrap(listener.localAddress?.port))
        // The client has failed by now, but its packet may still be on its way through the listener.
        let deadline = ContinuousClock.now + .seconds(60)
        while captured.offer == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        return try XCTUnwrap(captured.offer, "The client sent no key-exchange packet")
    }
}

struct KeyExchangeOffer: Equatable {
    var keyExchange: [String]
    var hostKeys: [String]
    var ciphersToServer: [String]
    var ciphersToClient: [String]

    /// The identification line, then one unencrypted packet: length, padding length, message 20
    /// (`SSH_MSG_KEXINIT`), a 16-byte cookie and ten comma-separated name lists (RFC 4253, section 7.1).
    init?(reading bytes: ByteBuffer) {
        var bytes = bytes
        guard let lineEnd = bytes.readableBytesView.firstIndex(of: 0x0A) else { return nil }
        bytes.moveReaderIndex(to: lineEnd + 1)
        guard let length = bytes.readInteger(as: UInt32.self), length < 1 << 20,
              var packet = bytes.readSlice(length: Int(length)),
              packet.readInteger(as: UInt8.self) != nil, packet.readInteger(as: UInt8.self) == 20,
              packet.readSlice(length: 16) != nil else { return nil }
        var lists: [[String]] = []
        for _ in 0..<10 {
            guard let count = packet.readInteger(as: UInt32.self), let names = packet.readString(length: Int(count)) else { return nil }
            lists.append(names.split(separator: ",").map(String.init))
        }
        keyExchange = lists[0]; hostKeys = lists[1]; ciphersToServer = lists[2]; ciphersToClient = lists[3]
    }
}

private final class CapturedOffer: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: KeyExchangeOffer?
    var offer: KeyExchangeOffer? { lock.lock(); defer { lock.unlock() }; return stored }
    func keep(_ offer: KeyExchangeOffer) { lock.lock(); if stored == nil { stored = offer }; lock.unlock() }
}

private final class OfferReader: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    private let captured: CapturedOffer
    private var received = ByteBuffer()

    init(_ captured: CapturedOffer) { self.captured = captured }

    func channelActive(context: ChannelHandlerContext) {
        context.writeAndFlush(NIOAny(ByteBuffer(string: "SSH-2.0-OfferReader\r\n")), promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var bytes = unwrapInboundIn(data)
        received.writeBuffer(&bytes)
        guard let offer = KeyExchangeOffer(reading: received) else { return }
        captured.keep(offer)
        context.close(promise: nil)
    }
}

private final class OfferSecrets: IdentitySecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var data: [String: Data] = [:]
    func save(_ value: Data, reference: String) throws { lock.lock(); defer { lock.unlock() }; data[reference] = value }
    func load(reference: String) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        guard let value = data[reference] else { throw IdentityError.missingSecret }
        return value
    }
    func delete(reference: String) throws { lock.lock(); defer { lock.unlock() }; data.removeValue(forKey: reference) }
}
