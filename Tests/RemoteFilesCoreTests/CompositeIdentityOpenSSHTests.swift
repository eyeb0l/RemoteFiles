import XCTest
import Foundation
import Crypto
import NIOCore
import NIOPosix
import Citadel
@testable import NIOSSH
@testable import RemoteFilesCore

#if os(macOS)
/// An `ssh-mldsa44-ed25519` identity made by OpenSSH 10.6p2, imported by the app's own importer and
/// used by its own transport against that release's server.
///
/// Run with `REMOTEFILES_OPENSSH_SUITE=10.6p2 scripts/test-openssh.sh`. Without the suite every test
/// here is skipped, and a skip is not a login. With it, a missing prerequisite is a failure.
///
/// Each test starts its own server with the policy it names, so one run covers every policy whatever
/// the launcher's own listener accepts; `testTheLaunchersOwnListenerFollowsItsRecordedPolicy` covers that one.
final class CompositeIdentityOpenSSHTests: XCTestCase {
    private static let composite = "ssh-mldsa44-ed25519"
    private static let conventional = "ssh-ed25519,rsa-sha2-512,rsa-sha2-256,ecdsa-sha2-nistp256,ecdsa-sha2-nistp384,ecdsa-sha2-nistp521"
    private static let hybrid = "mlkem768x25519-sha256"
    private static let report = Data("# Fixture report\n\nRead over independent OpenSSH.\n".utf8)

    // MARK: Upstream defaults

    /// The first milestone: the release's own defaults accept the key the app imported, the server names
    /// that key's fingerprint, and the app reads the fixture's bytes over SFTP.
    func testUpstreamDefaultsAcceptTheImportedIdentityAndServeTheReportExactly() async throws {
        let suite = try Suite(), stores = try Stores(suite: suite)
        let config = try suite.configuration(without: "PubkeyAcceptedAlgorithms")
        let policy = try suite.effectivePolicy(config: config)
        XCTAssertEqual(policy["pubkeyacceptedalgorithms"], try suite.releaseDefault("pubkeyacceptedalgorithms"))
        XCTAssertTrue(policy["pubkeyacceptedalgorithms", default: ""].split(separator: ",").contains(Substring(Self.composite)))
        XCTAssertEqual(policy["passwordauthentication"], "no")
        XCTAssertEqual(policy["kbdinteractiveauthentication"], "no")
        let server = try await startLimitedSSHD(sessions: 10, options: ["LogLevel=DEBUG1", "AuthorizedKeysFile=" + suite.path("composite_authorized_keys")],
                                                config: config)

        // The importer's public key and fingerprint are the ones this release's ssh-keygen gives the file.
        let identity = try await stores.importIdentity("composite-plain")
        let fingerprint = try suite.fingerprint("composite-plain")
        XCTAssertEqual(identity.algorithm, Self.composite)
        XCTAssertEqual(identity.publicKey, try suite.publicLine("composite-plain"))
        XCTAssertEqual(identity.fingerprint, fingerprint)
        XCTAssertEqual(try XCTUnwrap(Data(base64Encoded: String(identity.publicKey.split(separator: " ")[1]))).count, 1371)
        XCTAssertFalse(identity.requiresPassphrase)

        let profile = try await stores.profile(identity: identity, port: server.port)
        try await stores.pin(port: server.port)
        let service = stores.service()
        addTeardownBlock { await service.disconnect() }
        let path = suite.files + "/report.md"
        let bytes = try await service.readFile(profile: profile, path: path, limit: 4096)
        XCTAssertEqual(bytes, try Data(contentsOf: URL(fileURLWithPath: path)))
        XCTAssertEqual(bytes, Self.report)

        let log = try Self.text(server.logURL)
        XCTAssertEqual(Self.accepted(log), ["\(suite.username) MLDSA44-ED25519 \(fingerprint)"])
        XCTAssertEqual(Self.requests(log, method: "publickey"), 1, "One signed offer, with no earlier query to learn what is accepted")
        XCTAssertEqual(Self.agreedKeyExchanges(log), [Self.hybrid])
        let reported = await service.keyExchange(of: profile.id)
        XCTAssertEqual(reported, ConnectionKeyExchange(destination: Self.hybrid))
        Self.record("upstream defaults: sshd accepted \(Self.accepted(log)[0].redactingFingerprints); "
            + "fingerprint equals ssh-keygen's; key exchange \(Self.agreedKeyExchanges(log)[0]); report.md read, \(bytes.count) bytes equal")
    }

    // MARK: Composite only

    /// With only the composite algorithm and key authorised, that identity gets in and an ordinary one does not,
    /// while the bastion, configured separately, still admits its own Ed25519 control key.
    func testACompositeOnlyServerAdmitsOnlyTheCompositeIdentityWhileTheBastionKeepsItsControlKey() async throws {
        let suite = try Suite()
        let options = Self.compositeOnly(suite)
        let policy = try suite.effectivePolicy(config: "sshd_config", options: options)
        XCTAssertEqual(policy["pubkeyacceptedalgorithms"], Self.composite)
        XCTAssertEqual(policy["authorizedkeysfile"], suite.path("composite_authorized_keys"))
        let server = try await startLimitedSSHD(sessions: 10, options: options + ["LogLevel=DEBUG1"])
        let fingerprint = try suite.fingerprint("composite-plain")

        do {
            let stores = try Stores(suite: suite)
            let identity = try await stores.importIdentity("composite-plain")
            let profile = try await stores.profile(identity: identity, port: server.port)
            try await stores.pin(port: server.port)
            let service = stores.service()
            addTeardownBlock { await service.disconnect() }
            let bytes = try await service.readFile(profile: profile, path: suite.files + "/report.md", limit: 4096)
            XCTAssertEqual(bytes, Self.report)
            await service.disconnect()
        }
        XCTAssertEqual(Self.accepted(try Self.text(server.logURL)), ["\(suite.username) MLDSA44-ED25519 \(fingerprint)"])

        // The fixture's ordinary Ed25519 identity is refused by the same server.
        do {
            let stores = try Stores(suite: suite)
            let identity = try await stores.importIdentity("plain")
            let profile = try await stores.profile(identity: identity, port: server.port)
            try await stores.pin(port: server.port)
            let service = stores.service()
            addTeardownBlock { await service.disconnect() }
            do {
                _ = try await service.readFile(profile: profile, path: suite.files + "/report.md", limit: 4096)
                XCTFail("An Ed25519 identity must not get into a composite-only server")
            } catch RemoteFileError.authenticationFailed {}
        }
        XCTAssertEqual(Self.accepted(try Self.text(server.logURL)).count, 1)

        // Through the launcher's bastion: its own policy, its own Ed25519 key, and this destination's composite key.
        let bastion = try suite.effectivePolicy(config: "jump_config")
        XCTAssertFalse(bastion["pubkeyacceptedalgorithms", default: Self.composite].contains("mldsa"))
        XCTAssertEqual(bastion["authorizedkeysfile"], suite.path("jump-key.pub"))
        let stores = try Stores(suite: suite)
        let destination = try await stores.importIdentity("composite-plain"), control = try await stores.importIdentity("jump-key")
        let profile = try await stores.profile(identity: destination, port: server.port, jump: (control, suite.jumpPort))
        let hop = HostEndpoint(host: "127.0.0.1", port: suite.jumpPort)
        try await stores.pin("jump-host-pinned.pub", port: suite.jumpPort)
        try await stores.pin(port: server.port, via: hop)
        let hopLog = URL(fileURLWithPath: suite.path("jump-sshd.log")), hopBefore = try Self.text(hopLog).count
        let service = stores.service()
        addTeardownBlock { await service.disconnect() }
        let bytes = try await service.readFile(profile: profile, path: suite.files + "/report.md", limit: 4096)
        XCTAssertEqual(bytes, Self.report)
        let reported = await service.keyExchange(of: profile.id)
        XCTAssertEqual(reported, ConnectionKeyExchange(destination: Self.hybrid, jumpHost: Self.hybrid))
        let hopAdded = String(try Self.text(hopLog).dropFirst(hopBefore))
        XCTAssertEqual(Self.accepted(hopAdded), ["\(suite.username) ED25519 \(try suite.fingerprint("jump-key"))"])
        XCTAssertFalse(hopAdded.contains("Failed publickey"), "The destination's key is never offered to the bastion")
        XCTAssertFalse(hopAdded.contains("MLDSA44"))
        XCTAssertEqual(Self.accepted(try Self.text(server.logURL)), Array(repeating: "\(suite.username) MLDSA44-ED25519 \(fingerprint)", count: 2))
        Self.record("composite only: destination accepted \(Self.accepted(try Self.text(server.logURL))[1].redactingFingerprints); "
            + "bastion accepted \(Self.accepted(hopAdded)[0].redactingFingerprints); Ed25519 refused by the destination; "
            + "key exchange \(reported?.destination ?? "none") via \(reported?.jumpHost ?? "none")")
    }

    /// Two different composite identities, one for each hop, each accepted only by its own server.
    func testDistinctCompositeIdentitiesAuthenticateTheirOwnHops() async throws {
        let suite = try Suite(), stores = try Stores(suite: suite)
        let bastion = try await startLimitedSSHD(sessions: 10, options: [
            "LogLevel=DEBUG1", "PubkeyAcceptedAlgorithms=" + Self.composite, "AuthorizedKeysFile=" + suite.path("composite-jump.pub"),
        ], config: "jump_config")
        let server = try await startLimitedSSHD(sessions: 10, options: Self.compositeOnly(suite) + ["LogLevel=DEBUG1"])
        let destination = try await stores.importIdentity("composite-plain"), hopIdentity = try await stores.importIdentity("composite-jump")
        XCTAssertNotEqual(destination.fingerprint, hopIdentity.fingerprint)
        let hop = HostEndpoint(host: "127.0.0.1", port: bastion.port)
        try await stores.pin("jump-host-pinned.pub", port: bastion.port)
        try await stores.pin(port: server.port, via: hop)

        // The identities the wrong way round stop at the bastion: nothing reaches the destination.
        let swapped = try await stores.profile(identity: hopIdentity, port: server.port, jump: (destination, bastion.port))
        let refused = stores.service()
        addTeardownBlock { await refused.disconnect() }
        do {
            _ = try await refused.readFile(profile: swapped, path: suite.files + "/report.md", limit: 4096)
            XCTFail("The destination's identity must not open the bastion")
        } catch RemoteFileError.authenticationFailed {}
        XCTAssertTrue(Self.accepted(try Self.text(bastion.logURL)).isEmpty)
        XCTAssertEqual(Self.clients(try Self.text(server.logURL)), 0, "No tunnel is opened by a bastion that refused the login")
        await refused.disconnect()

        let profile = try await stores.profile(identity: destination, port: server.port, jump: (hopIdentity, bastion.port))
        let service = stores.service()
        addTeardownBlock { await service.disconnect() }
        let bytes = try await service.readFile(profile: profile, path: suite.files + "/report.md", limit: 4096)
        XCTAssertEqual(bytes, Self.report)
        let hopLog = try Self.text(bastion.logURL), log = try Self.text(server.logURL)
        XCTAssertEqual(Self.accepted(hopLog), ["\(suite.username) MLDSA44-ED25519 \(hopIdentity.fingerprint)"])
        XCTAssertEqual(Self.accepted(log), ["\(suite.username) MLDSA44-ED25519 \(destination.fingerprint)"])
        XCTAssertFalse(log.contains(hopIdentity.fingerprint), "The bastion's key is never offered to the destination")
        XCTAssertEqual(Self.requests(log, method: "publickey"), 1)
        XCTAssertEqual(Self.clients(log), 1, "The destination met one SSH client in all: the accepted one")
        let reported = await service.keyExchange(of: profile.id)
        XCTAssertEqual(reported, ConnectionKeyExchange(destination: Self.hybrid, jumpHost: Self.hybrid))
        Self.record("two hops: bastion accepted \(Self.accepted(hopLog)[0].redactingFingerprints), "
            + "destination accepted \(Self.accepted(log)[0].redactingFingerprints)")
    }

    /// A passphrase-protected composite key: nothing is saved or connected without the passphrase, the locked
    /// identity is asked for before any socket opens, and the unlocked key is the one the server accepts.
    func testAPassphraseProtectedCompositeIdentityUnlocksOnlyWithItsPassphraseAndSignsIn() async throws {
        let suite = try Suite(), stores = try Stores(suite: suite)
        let server = try await startLimitedSSHD(sessions: 10, options: Self.compositeOnly(suite) + ["LogLevel=DEBUG1"])
        let file = "composite-rounds-16", passphrase = "fixture-passphrase"
        do { _ = try await stores.importIdentity(file); XCTFail("An encrypted key needs its passphrase") }
        catch { XCTAssertEqual(error as? IdentityError, .missingPassphrase) }
        do { _ = try await stores.importIdentity(file, passphrase: "not-the-passphrase"); XCTFail("A wrong passphrase must not import") }
        catch { XCTAssertEqual(error as? IdentityError, .decryptionFailed) }
        XCTAssertTrue(stores.secrets.isEmpty, "A failed import saves nothing")

        let identity = try await stores.importIdentity(file, passphrase: passphrase)
        XCTAssertEqual(identity.algorithm, Self.composite)
        XCTAssertTrue(identity.requiresPassphrase)
        XCTAssertFalse(identity.supportsBiometricUnlock)
        XCTAssertEqual(identity.publicKey, try suite.publicLine(file))
        XCTAssertEqual(identity.fingerprint, try suite.fingerprint(file))
        let exported = try await stores.identities.exportOpenSSH(identity)
        XCTAssertTrue(exported == Data(try suite.text(file).utf8), "The stored original is the encrypted file, byte for byte")

        let profile = try await stores.profile(identity: identity, port: server.port)
        try await stores.pin(port: server.port)
        let service = stores.service()
        addTeardownBlock { await service.disconnect() }
        await stores.identities.clearSession()
        do {
            _ = try await service.readFile(profile: profile, path: suite.files + "/report.md", limit: 4096)
            XCTFail("A locked identity must be asked for")
        } catch let error as ConnectionIdentityUnlockRequired { XCTAssertEqual(error.identity.id, identity.id) }
        let connections = await service.metrics().connections
        XCTAssertEqual(connections, 0, "The passphrase is asked for before any socket opens")
        XCTAssertEqual(Self.clients(try Self.text(server.logURL)), 0)
        do { _ = try await stores.identities.unlock(identity, passphrase: "not-the-passphrase"); XCTFail("A wrong passphrase must not unlock") }
        catch { XCTAssertEqual(error as? IdentityError, .decryptionFailed) }
        do { _ = try await stores.identities.unlock(identity); XCTFail("A failed unlock leaves nothing unlocked") }
        catch { XCTAssertEqual(error as? IdentityError, .missingPassphrase) }

        _ = try await stores.identities.unlock(identity, passphrase: passphrase)
        let bytes = try await service.readFile(profile: profile, path: suite.files + "/report.md", limit: 4096)
        XCTAssertEqual(bytes, Self.report)
        XCTAssertEqual(Self.accepted(try Self.text(server.logURL)), ["\(suite.username) MLDSA44-ED25519 \(identity.fingerprint)"])
        await service.disconnect()
        do { _ = try await stores.identities.unlock(identity); XCTFail("Disconnecting locks the key again") }
        catch { XCTAssertEqual(error as? IdentityError, .missingPassphrase) }
        Self.record("passphrase (16 rounds): locked identity asked for with 0 connections; "
            + "accepted \(Self.accepted(try Self.text(server.logURL))[0].redactingFingerprints)")
    }

    /// The composite key this release encrypted with no round count given, so with its default of 32, unlocks
    /// and signs in; the fixture's 33-round key is refused before a passphrase could matter.
    func testACompositeIdentityEncryptedWithTheReleasesDefaultRoundsUnlocksAndSignsIn() async throws {
        let suite = try Suite(), stores = try Stores(suite: suite)
        let server = try await startLimitedSSHD(sessions: 10, options: Self.compositeOnly(suite) + ["LogLevel=DEBUG1"])
        let file = "composite-encrypted", passphrase = "fixture-passphrase"
        let header = try EncryptedContainer.header(of: try suite.text(file))
        XCTAssertEqual(header.cipher, "aes256-ctr"); XCTAssertEqual(header.kdf, "bcrypt")
        XCTAssertEqual(header.rounds, 32, "OpenSSH 10.6p2's default")
        do { _ = try await stores.importIdentity(file, passphrase: "not-the-passphrase"); XCTFail("A wrong passphrase must not import") }
        catch { XCTAssertEqual(error as? IdentityError, .decryptionFailed) }
        XCTAssertTrue(stores.secrets.isEmpty)
        let identity = try await stores.importIdentity(file, passphrase: passphrase)
        XCTAssertTrue(identity.requiresPassphrase)
        XCTAssertEqual(identity.publicKey, try suite.publicLine(file))
        XCTAssertEqual(identity.fingerprint, try suite.fingerprint(file))
        let exported = try await stores.identities.exportOpenSSH(identity)
        XCTAssertTrue(exported == Data(try suite.text(file).utf8), "The stored original is the encrypted file, byte for byte")
        await stores.identities.clearSession()

        let profile = try await stores.profile(identity: identity, port: server.port)
        try await stores.pin(port: server.port)
        let service = stores.service()
        addTeardownBlock { await service.disconnect() }
        do {
            _ = try await service.readFile(profile: profile, path: suite.files + "/report.md", limit: 4096)
            XCTFail("A locked identity must be asked for")
        } catch let error as ConnectionIdentityUnlockRequired { XCTAssertEqual(error.identity.id, identity.id) }
        XCTAssertEqual(Self.clients(try Self.text(server.logURL)), 0, "The passphrase is asked for before any socket opens")
        _ = try await stores.identities.unlock(identity, passphrase: passphrase)
        let bytes = try await service.readFile(profile: profile, path: suite.files + "/report.md", limit: 4096)
        XCTAssertEqual(bytes, Self.report)
        XCTAssertEqual(Self.accepted(try Self.text(server.logURL)), ["\(suite.username) MLDSA44-ED25519 \(identity.fingerprint)"])

        XCTAssertEqual(try EncryptedContainer.header(of: try suite.text("unsupported")).rounds, 33)
        for refused in [passphrase, nil] {
            do { _ = try await stores.importIdentity("unsupported", passphrase: refused); XCTFail("33 rounds must be refused") }
            catch { guard case IdentityError.unsupportedFormat = error else { return XCTFail("33 rounds: \(error)") } }
        }
        Self.record("passphrase (default, \(header.rounds ?? 0) rounds): accepted \(Self.accepted(try Self.text(server.logURL))[0].redactingFingerprints); "
            + "33-round key refused")
    }

    // MARK: Refusals

    /// A server that leaves the composite algorithm out refuses the login, and the app sends it nothing else:
    /// no second key although the store holds one this server would accept, and no password.
    func testAServerThatExcludesTheCompositeAlgorithmRefusesItAndIsOfferedNothingElse() async throws {
        let suite = try Suite(), stores = try Stores(suite: suite)
        let authorised = try suite.write(try suite.text("composite-plain.pub") + suite.text("plain.pub"), named: "excluded_authorized_keys")
        let options = ["PubkeyAcceptedAlgorithms=" + Self.conventional, "AuthorizedKeysFile=" + authorised]
        let policy = try suite.effectivePolicy(config: "sshd_config", options: options)
        XCTAssertEqual(policy["pubkeyacceptedalgorithms"], Self.conventional)
        let server = try await startLimitedSSHD(sessions: 10, options: options + ["LogLevel=DEBUG2"])
        let composite = try await stores.importIdentity("composite-plain"), ordinary = try await stores.importIdentity("plain")
        let profile = try await stores.profile(identity: composite, port: server.port, alsoHolding: [ordinary])
        try await stores.pin(port: server.port)
        let service = stores.service()
        addTeardownBlock { await service.disconnect() }
        do {
            _ = try await service.readFile(profile: profile, path: suite.files + "/report.md", limit: 4096)
            XCTFail("A server that excludes the algorithm must refuse the identity")
        } catch RemoteFileError.authenticationFailed {}
        let connections = await service.metrics().connections
        XCTAssertEqual(connections, 0)
        try await waitForLog(server.logURL, containing: "Connection closed by authenticating user")
        let log = try Self.text(server.logURL)
        XCTAssertTrue(Self.accepted(log).isEmpty)
        XCTAssertEqual(Self.requests(log, method: "publickey"), 1, "The composite key is offered once")
        XCTAssertEqual(Self.requests(log, method: "password"), 0)
        XCTAssertEqual(Self.requests(log, method: "keyboard-interactive"), 0)
        XCTAssertTrue(log.contains("signature algorithm \(Self.composite) not in PubkeyAcceptedAlgorithms"), log)
        XCTAssertFalse(log.contains(ordinary.fingerprint), "The other key in the store is never offered")
        XCTAssertFalse(log.contains("signature algorithm ssh-ed25519"), "No Ed25519 key or component is offered in the composite key's place")
        XCTAssertFalse(log.contains("ED25519 SHA256:"), "No key of any kind is named as tried or accepted")

        // The ordinary identity, selected for itself in its own connection, is the control.
        let control = try await stores.profile(identity: ordinary, port: server.port, alsoHolding: [composite])
        let bytes = try await service.readFile(profile: control, path: suite.files + "/report.md", limit: 4096)
        XCTAssertEqual(bytes, Self.report)
        XCTAssertEqual(Self.accepted(try Self.text(server.logURL)), ["\(suite.username) ED25519 \(ordinary.fingerprint)"])
        Self.record("excluded: \(Self.requests(log, method: "publickey")) publickey request, 0 password, 0 keyboard-interactive, "
            + "0 accepted; control accepted \(Self.accepted(try Self.text(server.logURL))[0].redactingFingerprints)")
    }

    /// OpenSSH 10.5 knows only the experimental name, so its defaults refuse the composite identity even when
    /// `authorized_keys` lists it. The app offers it once and nothing else.
    func testTheReleaseBeforeRefusesTheCompositeIdentityAndIsOfferedNothingElse() async throws {
        let suite = try Suite(), stores = try Stores(suite: suite), sshd = try suite.previousSSHD()
        let authorised = try suite.write(try suite.text("composite-plain.pub") + suite.text("plain.pub"), named: "previous_authorized_keys")
        let config = try suite.configuration(without: "PubkeyAcceptedAlgorithms")
        let server = try await startLimitedSSHD(sessions: 10, options: ["AuthorizedKeysFile=" + authorised, "LogLevel=DEBUG2"],
                                                config: config, sshd: sshd)
        let composite = try await stores.importIdentity("composite-plain"), ordinary = try await stores.importIdentity("plain")
        let profile = try await stores.profile(identity: composite, port: server.port, alsoHolding: [ordinary])
        try await stores.pin(port: server.port)
        let service = stores.service()
        addTeardownBlock { await service.disconnect() }
        do {
            _ = try await service.readFile(profile: profile, path: suite.files + "/report.md", limit: 4096)
            XCTFail("OpenSSH 10.5 has no ssh-mldsa44-ed25519")
        } catch RemoteFileError.authenticationFailed {}
        try await waitForLog(server.logURL, containing: "Connection closed by authenticating user")
        let log = try Self.text(server.logURL)
        XCTAssertTrue(log.contains("OpenSSH_10.5"), "The refusal must come from the previous release")
        XCTAssertTrue(log.contains("unsupported public key algorithm: \(Self.composite)"), log)
        XCTAssertTrue(Self.accepted(log).isEmpty)
        XCTAssertEqual(Self.requests(log, method: "publickey"), 1, "The composite key is offered once")
        XCTAssertEqual(Self.requests(log, method: "password"), 0)
        XCTAssertEqual(Self.requests(log, method: "keyboard-interactive"), 0)
        XCTAssertFalse(log.contains(ordinary.fingerprint), "The other key in the store is never offered")

        let control = try await stores.profile(identity: ordinary, port: server.port, alsoHolding: [composite])
        let bytes = try await service.readFile(profile: control, path: suite.files + "/report.md", limit: 4096)
        XCTAssertEqual(bytes, Self.report)
        XCTAssertEqual(Self.accepted(try Self.text(server.logURL)), ["\(suite.username) ED25519 \(ordinary.fingerprint)"])
        Self.record("OpenSSH 10.5p1 defaults: 1 publickey request, 0 password, 0 keyboard-interactive, 0 accepted; "
            + "control accepted \(Self.accepted(try Self.text(server.logURL))[0].redactingFingerprints)")
    }

    /// A key OpenSSH 10.5 itself generated is refused with advice to generate it again, with or without its
    /// passphrase, and nothing of it is kept.
    func testAKeyTheReleaseBeforeGeneratedIsRefusedWithAdviceToGenerateItAgain() async throws {
        let suite = try Suite(), stores = try Stores(suite: suite)
        _ = try suite.previousSSHD()
        for (file, passphrase) in [("superseded-plain", nil), ("superseded-encrypted", nil), ("superseded-encrypted", "fixture-passphrase")] as [(String, String?)] {
            XCTAssertTrue(try suite.text(file + ".pub").hasPrefix(CompositeIdentityPolicy.supersededAlgorithm + " "))
            do { _ = try await stores.importIdentity(file, passphrase: passphrase); XCTFail("\(file) must be refused") }
            catch { XCTAssertEqual(error as? IdentityError, .unsupportedFormat(CompositeIdentityPolicy.supersededMessage)) }
        }
        XCTAssertTrue(stores.secrets.isEmpty)
        Self.record("OpenSSH 10.5p1's own key: refused as superseded, plain and encrypted")
    }

    /// A composite key the server does not list is refused after its one offer, and the listed one still works.
    func testAnUnauthorisedCompositeKeyIsRefusedAfterItsOneOffer() async throws {
        let suite = try Suite(), stores = try Stores(suite: suite)
        let server = try await startLimitedSSHD(sessions: 10, options: Self.compositeOnly(suite) + ["LogLevel=DEBUG1"])
        let stranger = try await stores.importIdentity("composite-unauthorised"), listed = try await stores.importIdentity("composite-plain")
        try await stores.pin(port: server.port)
        let service = stores.service()
        addTeardownBlock { await service.disconnect() }
        let refused = try await stores.profile(identity: stranger, port: server.port, alsoHolding: [listed])
        do {
            _ = try await service.readFile(profile: refused, path: suite.files + "/report.md", limit: 4096)
            XCTFail("A key the server does not list must be refused")
        } catch RemoteFileError.authenticationFailed {}
        try await waitForLog(server.logURL, containing: "Connection closed by authenticating user")
        let log = try Self.text(server.logURL)
        XCTAssertTrue(Self.accepted(log).isEmpty)
        XCTAssertEqual(Self.requests(log, method: "publickey"), 1)
        XCTAssertTrue(log.contains("Failed publickey for \(suite.username)"), log)
        XCTAssertTrue(log.contains("MLDSA44-ED25519 " + stranger.fingerprint))
        XCTAssertFalse(log.contains(listed.fingerprint), "The listed key is not tried in its place")
        let profile = try await stores.profile(identity: listed, port: server.port, alsoHolding: [stranger])
        let bytes = try await service.readFile(profile: profile, path: suite.files + "/report.md", limit: 4096)
        XCTAssertEqual(bytes, Self.report)
    }

    /// With the requirement, a classical-only destination and then a classical-only bastion are refused at the
    /// key exchange, which is before either is sent an authentication request, so before anything is signed for it.
    func testRequiringAPostQuantumKeyExchangeRefusesAClassicalHopBeforeAnythingIsSigned() async throws {
        let suite = try Suite()
        let classical = "KexAlgorithms=curve25519-sha256,ecdh-sha2-nistp256"
        do {
            let stores = try Stores(suite: suite)
            let server = try await startLimitedSSHD(sessions: 10, options: Self.compositeOnly(suite) + ["LogLevel=DEBUG1", classical])
            let identity = try await stores.importIdentity("composite-plain")
            let ordinary = try await stores.profile(identity: identity, port: server.port)
            var required = ordinary; required.requiresPostQuantumKeyExchange = true
            try await stores.pin(port: server.port)
            let service = stores.service()
            addTeardownBlock { await service.disconnect() }
            do {
                _ = try await service.readFile(profile: required, path: suite.files + "/report.md", limit: 4096)
                XCTFail("A classical-only destination must be refused")
            } catch RemoteFileError.securityFailure(let message) {
                XCTAssertEqual(message, SFTPRemoteFileService.noPostQuantumKeyExchange(jumpHost: false))
            }
            try await waitForLog(server.logURL, containing: "no matching key exchange method found")
            let refusal = try Self.text(server.logURL)
            XCTAssertFalse(refusal.contains("userauth-request"), "No authentication request, so no signature, reaches the refused server")
            XCTAssertTrue(Self.accepted(refusal).isEmpty)
            // Without the requirement the same server is reached, classically, with the same key.
            let bytes = try await service.readFile(profile: ordinary, path: suite.files + "/report.md", limit: 4096)
            XCTAssertEqual(bytes, Self.report)
            let reported = await service.keyExchange(of: ordinary.id)
            XCTAssertEqual(reported?.destination, Self.agreedKeyExchanges(try Self.text(server.logURL)).last)
            XCTAssertEqual(reported?.isPostQuantum, false)
            XCTAssertEqual(Self.accepted(try Self.text(server.logURL)).count, 1)
        }
        do {
            let stores = try Stores(suite: suite)
            let bastion = try await startLimitedSSHD(sessions: 10, options: [
                "LogLevel=DEBUG1", "PubkeyAcceptedAlgorithms=" + Self.composite, "AuthorizedKeysFile=" + suite.path("composite-jump.pub"), classical,
            ], config: "jump_config")
            let server = try await startLimitedSSHD(sessions: 10, options: Self.compositeOnly(suite) + ["LogLevel=DEBUG1"])
            let destination = try await stores.importIdentity("composite-plain"), hopIdentity = try await stores.importIdentity("composite-jump")
            var profile = try await stores.profile(identity: destination, port: server.port, jump: (hopIdentity, bastion.port))
            profile.requiresPostQuantumKeyExchange = true
            try await stores.pin("jump-host-pinned.pub", port: bastion.port)
            try await stores.pin(port: server.port, via: HostEndpoint(host: "127.0.0.1", port: bastion.port))
            let service = stores.service()
            addTeardownBlock { await service.disconnect() }
            do {
                _ = try await service.readFile(profile: profile, path: suite.files + "/report.md", limit: 4096)
                XCTFail("A classical-only bastion must be refused")
            } catch RemoteFileError.securityFailure(let message) {
                XCTAssertEqual(message, SFTPRemoteFileService.noPostQuantumKeyExchange(jumpHost: true))
            }
            try await waitForLog(bastion.logURL, containing: "no matching key exchange method found")
            XCTAssertFalse(try Self.text(bastion.logURL).contains("userauth-request"), "Nothing is signed for the refused bastion")
            await service.disconnect()
            XCTAssertEqual(Self.clients(try Self.text(server.logURL)), 0, "The destination behind it is never reached")
        }
        Self.record("require post-quantum: classical-only destination and bastion refused with no userauth-request logged")
    }

    /// An unknown host key, then a changed one, each stop the connection before the composite key is offered.
    func testAnUnknownOrChangedHostKeyStopsBeforeTheCompositeKeyIsOffered() async throws {
        let suite = try Suite(), stores = try Stores(suite: suite)
        let server = try await startLimitedSSHD(sessions: 10, options: Self.compositeOnly(suite) + ["LogLevel=DEBUG1"])
        let identity = try await stores.importIdentity("composite-plain")
        let profile = try await stores.profile(identity: identity, port: server.port)
        let endpoint = HostEndpoint(host: "127.0.0.1", port: server.port)
        let pinned = try HostKeyDetails(publicKey: NIOSSHPublicKey(openSSHPublicKey: try suite.text("host-pinned.pub")))
        let service = stores.service()
        addTeardownBlock { await service.disconnect() }
        do {
            _ = try await service.readFile(profile: profile, path: suite.files + "/report.md", limit: 4096)
            XCTFail("An unknown host must stop the connection")
        } catch HostTrustError.unknown(let seen, let key) {
            XCTAssertEqual(seen, endpoint)
            XCTAssertEqual(key, pinned, "What the server presented is the key derived from the fixture's private host key")
        }
        let other = try HostKeyDetails(publicKey: NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey)
        try await stores.trust.trustUnknown(endpoint: endpoint, key: other)
        do {
            _ = try await service.readFile(profile: profile, path: suite.files + "/report.md", limit: 4096)
            XCTFail("A changed host key must stop the connection")
        } catch HostTrustError.changed(let seen, let previous, let current) {
            XCTAssertEqual(seen, endpoint); XCTAssertEqual(previous, other); XCTAssertEqual(current, pinned)
        }
        let log = try Self.text(server.logURL)
        XCTAssertFalse(log.contains("userauth-request"), "Neither refusal reaches authentication")
        XCTAssertTrue(Self.accepted(log).isEmpty)
    }

    // MARK: A session in use

    /// The server re-keys several times while a file is read. The session stays the one the composite key opened.
    func testRekeyingDuringAReadKeepsTheSessionTheCompositeKeyOpened() async throws {
        let suite = try Suite(), stores = try Stores(suite: suite)
        let server = try await startLimitedSSHD(sessions: 10, options: Self.compositeOnly(suite) + ["LogLevel=DEBUG3", "RekeyLimit=32K"])
        let identity = try await stores.importIdentity("composite-plain")
        var profile = try await stores.profile(identity: identity, port: server.port)
        profile.requiresPostQuantumKeyExchange = true
        try await stores.pin(port: server.port)
        let service = stores.service()
        addTeardownBlock { await service.disconnect() }
        _ = try await service.listDirectory(profile: profile, path: suite.files)
        let path = suite.files + "/large-report.md"
        let bytes = try await service.readFile(profile: profile, path: path, limit: 262_144)
        XCTAssertEqual(bytes, try Data(contentsOf: URL(fileURLWithPath: path)))
        let log = try Self.text(server.logURL)
        let exchanges = log.components(separatedBy: "SSH2_MSG_NEWKEYS received").count - 1
        XCTAssertGreaterThanOrEqual(exchanges, 2)
        XCTAssertTrue(log.contains("will use strict KEX ordering"))
        XCTAssertEqual(Self.accepted(log), ["\(suite.username) MLDSA44-ED25519 \(identity.fingerprint)"], "One login, however many re-keys")
        XCTAssertEqual(Set(Self.agreedKeyExchanges(log)), [Self.hybrid])
        let metrics = await service.metrics()
        XCTAssertEqual(metrics.connections, 1)
        let reported = await service.keyExchange(of: profile.id)
        XCTAssertEqual(reported, ConnectionKeyExchange(destination: Self.hybrid))
        Self.record("re-key: \(exchanges) key exchanges on one session, all \(Self.hybrid), \(bytes.count) bytes read equal")
    }

    /// The offer the app makes a server is the same before and after a composite login in this process, and the
    /// SSH stack has been told of no new key type.
    func testACompositeLoginLeavesTheNextConnectionsOfferUnchanged() async throws {
        let suite = try Suite(), stores = try Stores(suite: suite)
        let server = try await startLimitedSSHD(sessions: 10, options: Self.compositeOnly(suite) + ["LogLevel=DEBUG2"])
        let identity = try await stores.importIdentity("composite-plain"), ordinary = try await stores.importIdentity("plain")
        let profile = try await stores.profile(identity: identity, port: server.port, alsoHolding: [ordinary])
        try await stores.pin(port: server.port)

        func offer(_ identity: IdentityMetadata) async throws -> KeyExchangeOffer {
            let service = stores.service()
            addTeardownBlock { await service.disconnect() }
            return try await captureKeyExchangeOffer { port in
                let probe = ConnectionProfile(name: "Offer", host: "127.0.0.1", port: port, username: "offer", identityID: identity.id,
                                              startingDirectory: "/")
                var saved = await stores.metadata.snapshot(); saved.connections.append(probe)
                try await stores.metadata.save(saved)
                _ = try? await service.listDirectory(profile: probe, path: "/")
            }
        }
        let before = try await offer(ordinary)
        let service = stores.service()
        addTeardownBlock { await service.disconnect() }
        let bytes = try await service.readFile(profile: profile, path: suite.files + "/report.md", limit: 4096)
        XCTAssertEqual(bytes, Self.report)
        XCTAssertEqual(Self.accepted(try Self.text(server.logURL)).count, 1)
        let whileConnected = try await offer(identity)
        await service.disconnect()
        let after = try await offer(ordinary)
        XCTAssertEqual(whileConnected, before); XCTAssertEqual(after, before)
        XCTAssertEqual(SSHKeyExchangeStateMachine.supportedServerHostKeyAlgorithms, SSHKeyExchangeStateMachine.bundledServerHostKeyAlgorithms,
                       "Signing in with the composite key registered nothing")
        XCTAssertEqual(before.hostKeys, ["ssh-ed25519", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp521"])
        XCTAssertEqual(before.ciphersToServer, ["aes256-gcm@openssh.com", "aes128-gcm@openssh.com"])
        XCTAssertEqual(before.ciphersToClient, before.ciphersToServer)
        XCTAssertEqual(before.keyExchange, [
            "mlkem768x25519-sha256", "sntrup761x25519-sha512", "sntrup761x25519-sha512@openssh.com",
            "ecdh-sha2-nistp384", "ecdh-sha2-nistp256", "ecdh-sha2-nistp521", "curve25519-sha256", "curve25519-sha256@libssh.org",
            "kex-strict-c", "kex-strict-c-v00@openssh.com",
        ])
        // The server's own record of what the client proposed on the composite login is that same offer.
        let log = try Self.text(server.logURL)
        let proposal = try XCTUnwrap(log.range(of: "peer client KEXINIT proposal").map { log[$0.upperBound...] })
        func proposed(_ label: String) -> [String]? {
            guard let line = proposal.split(whereSeparator: \.isNewline).first(where: { $0.contains("debug2: \(label): ") }),
                  let start = line.range(of: "\(label): ") else { return nil }
            return line[start.upperBound...].replacingOccurrences(of: " [preauth]", with: "").trimmingCharacters(in: .whitespaces)
                .split(separator: ",").map(String.init)
        }
        XCTAssertEqual(proposed("KEX algorithms"), before.keyExchange)
        XCTAssertEqual(proposed("host key algorithms"), before.hostKeys)
        XCTAssertEqual(proposed("ciphers ctos"), before.ciphersToServer)
        XCTAssertEqual(proposed("ciphers stoc"), before.ciphersToClient)
        Self.record("offer: unchanged before, during and after a composite login; server recorded host keys "
            + "\(proposed("host key algorithms")?.joined(separator: ",") ?? "none"), ciphers \(proposed("ciphers ctos")?.joined(separator: ",") ?? "none")")
    }

    // MARK: Signatures checked by OpenSSH, and OpenSSH's checked by the app

    /// Signatures are randomised, so no vector covers the ones made here. OpenSSH verifies one the imported key
    /// made, the app verifies one OpenSSH made with the same file, and each rejects the other's over changed bytes.
    func testOpenSSHAndTheAppVerifyEachOthersCompositeSignatures() async throws {
        let suite = try Suite(), stores = try Stores(suite: suite)
        let identity = try await stores.importIdentity("composite-plain")
        let blob = try XCTUnwrap(Data(base64Encoded: String(identity.publicKey.split(separator: " ")[1])))
        let publicKey = try MLDSA44Ed25519PublicKey(sshWireRepresentation: blob)
        let folder = URL(fileURLWithPath: try suite.folder("signatures"))
        let message = Data("Composite signature cross-check \(UUID().uuidString)\n".utf8), namespace = "remotefiles-fixture"
        let messageURL = folder.appendingPathComponent("message"), alteredURL = folder.appendingPathComponent("altered")
        try message.write(to: messageURL); try (message + Data([0x21])).write(to: alteredURL)
        let signers = folder.appendingPathComponent("allowed_signers")
        try Data("fixture \(identity.publicKey)\n".utf8).write(to: signers)

        // OpenSSH signs with the file the app imported; the app verifies both halves.
        let signed = try Suite.run(OpenSSHTools.keygen, ["-Y", "sign", "-f", suite.path("composite-plain"), "-n", namespace, messageURL.path])
        XCTAssertEqual(signed.status, 0, signed.error)
        let theirs = try SSHSignatureFile(armored: try Self.text(folder.appendingPathComponent("message.sig")))
        XCTAssertEqual(theirs.publicKey, blob)
        XCTAssertEqual(theirs.namespace, namespace)
        XCTAssertEqual(theirs.hashAlgorithm, "sha512")
        XCTAssertEqual(theirs.signature.count, 4 + 19 + 4 + 2484)
        let theirSignature = try MLDSA44Ed25519Signature(sshWireRepresentation: theirs.signature)
        XCTAssertTrue(publicKey.isValidSignature(theirSignature, for: theirs.signedData(for: message)))
        XCTAssertFalse(publicKey.isValidSignature(theirSignature, for: theirs.signedData(for: message + Data([0x21]))))
        for half in [0, 2420] {
            var altered = theirSignature.rawRepresentation; altered[altered.startIndex + half] ^= 0x01
            XCTAssertFalse(publicKey.isValidSignature(try MLDSA44Ed25519Signature(rawRepresentation: altered), for: theirs.signedData(for: message)),
                           "An altered \(half == 0 ? "ML-DSA" : "Ed25519") half must fail the whole signature")
        }

        // The app signs with the key it unlocked; OpenSSH verifies, and rejects it for other bytes.
        guard case .mldsa44Ed25519(let key) = try await stores.identities.unlock(identity) else { return XCTFail("The composite key is used as itself") }
        var ours = SSHSignatureFile(publicKey: blob, namespace: namespace, hashAlgorithm: "sha512", signature: Data())
        var wire = ByteBuffer()
        wire.writeInteger(UInt32(Self.composite.utf8.count)); wire.writeString(Self.composite)
        _ = try key.signature(for: ours.signedData(for: message)).write(to: &wire)
        ours.signature = Data(wire.readableBytesView)
        let oursURL = folder.appendingPathComponent("ours.sig")
        try Data(ours.armored.utf8).write(to: oursURL)
        let verify = ["-Y", "verify", "-f", signers.path, "-I", "fixture", "-n", namespace, "-s", oursURL.path]
        let good = try Suite.run(OpenSSHTools.keygen, verify, input: messageURL)
        XCTAssertEqual(good.status, 0, good.error + good.output)
        XCTAssertTrue(good.output.contains("Good \"\(namespace)\" signature for fixture with MLDSA44-ED25519 key \(identity.fingerprint)"), good.output)
        let bad = try Suite.run(OpenSSHTools.keygen, verify, input: alteredURL)
        XCTAssertNotEqual(bad.status, 0, "OpenSSH must reject the app's signature over other bytes")
        for half in [0, 2420] {
            var altered = ours
            altered.signature[altered.signature.startIndex + 4 + 19 + 4 + half] ^= 0x01
            let url = folder.appendingPathComponent("altered-\(half).sig")
            try Data(altered.armored.utf8).write(to: url)
            let result = try Suite.run(OpenSSHTools.keygen, ["-Y", "verify", "-f", signers.path, "-I", "fixture", "-n", namespace, "-s", url.path], input: messageURL)
            XCTAssertNotEqual(result.status, 0, "OpenSSH must reject an altered \(half == 0 ? "ML-DSA" : "Ed25519") half")
        }
        Self.record("signatures: OpenSSH verified the app's (\(good.output.trimmingCharacters(in: .whitespacesAndNewlines).redactingFingerprints)); "
            + "the app verified OpenSSH's; altered halves and messages rejected both ways")
    }

    // MARK: Around the transport

    /// No installer is given a composite key: the request cannot be made, so a spy that writes nothing is never
    /// called and the fixture's authorised keys stay as they were.
    func testNoInstallerIsAskedToInstallACompositeKey() async throws {
        let suite = try Suite(), stores = try Stores(suite: suite)
        let files = ["authorized_keys", "composite_authorized_keys"].map { URL(fileURLWithPath: suite.path($0)) }
        let before = try files.map { try Data(contentsOf: $0) }
        let identity = try await stores.importIdentity("composite-plain")
        let spy = NonWritingInstaller()
        do {
            let request = try PublicKeyInstallationRequest(host: "127.0.0.1", port: suite.port, username: suite.username, identity: identity)
            _ = try await spy.install(request, password: "never-sent")
            XCTFail("A composite identity must not make an installation request")
        } catch PublicKeyInstallationError.invalidPublicKey {}
        let calls = await spy.requests
        XCTAssertTrue(calls.isEmpty)
        XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, before)
    }

    /// The launcher's own listener, under whichever policy this run gave it.
    func testTheLaunchersOwnListenerFollowsItsRecordedPolicy() async throws {
        let suite = try Suite(), stores = try Stores(suite: suite)
        let identity = try await stores.importIdentity("composite-plain")
        let profile = try await stores.profile(identity: identity, port: suite.port)
        try await stores.pin(port: suite.port)
        let logURL = URL(fileURLWithPath: suite.path("sshd.log")), before = try Self.text(logURL).count
        let policy = try suite.effectivePolicy(config: "sshd_config")
        let service = stores.service()
        addTeardownBlock { await service.disconnect() }
        func added() throws -> String { String(try Self.text(logURL).dropFirst(before)) }
        switch suite.policy {
        case "upstream-defaults", "composite-only":
            if suite.policy == "composite-only" { XCTAssertEqual(policy["pubkeyacceptedalgorithms"], Self.composite) }
            else { XCTAssertEqual(policy["pubkeyacceptedalgorithms"], try suite.releaseDefault("pubkeyacceptedalgorithms")) }
            let bytes = try await service.readFile(profile: profile, path: suite.files + "/report.md", limit: 4096)
            XCTAssertEqual(bytes, Self.report)
            XCTAssertEqual(Self.accepted(try added()), ["\(suite.username) MLDSA44-ED25519 \(try suite.fingerprint("composite-plain"))"])
            let reported = await service.keyExchange(of: profile.id)
            XCTAssertEqual(reported, ConnectionKeyExchange(destination: Self.hybrid))
            Self.record("launcher listener (\(suite.policy)): accepted \(Self.accepted(try added())[0].redactingFingerprints); report.md read")
        case "conventional":
            XCTAssertEqual(policy["pubkeyacceptedalgorithms"], ProcessInfo.processInfo.environment["REMOTEFILES_TEST_PUBKEY_ALGORITHMS"] ?? Self.conventional)
            do {
                _ = try await service.readFile(profile: profile, path: suite.files + "/report.md", limit: 4096)
                XCTFail("The conventional allowlist excludes the composite algorithm")
            } catch RemoteFileError.authenticationFailed {}
            try await waitForLog(logURL, containing: "Connection closed by authenticating user", after: before)
            XCTAssertTrue(Self.accepted(try added()).isEmpty)
            Self.record("launcher listener (conventional): composite identity refused, nothing accepted")
        default:
            XCTFail("Unknown REMOTEFILES_TEST_USER_AUTH \(suite.policy)")
        }
    }

    // MARK: Helpers

    private static func compositeOnly(_ suite: Suite) -> [String] {
        ["PubkeyAcceptedAlgorithms=" + composite, "AuthorizedKeysFile=" + suite.path("composite_authorized_keys")]
    }

    private static func text(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

    /// "user KEYTYPE fingerprint" for each login the server accepted.
    private static func accepted(_ log: String) -> [String] {
        log.split(whereSeparator: \.isNewline).compactMap { line in
            guard let start = line.range(of: "Accepted publickey for "), let type = line.range(of: " ssh2: ") else { return nil }
            let user = line[start.upperBound...].split(separator: " ").first.map(String.init) ?? ""
            return user + " " + line[type.upperBound...].trimmingCharacters(in: .whitespaces)
        }
    }

    /// Authentication requests the server received for one method. It logs each at `DEBUG1`.
    private static func requests(_ log: String, method: String) -> Int {
        log.split(whereSeparator: \.isNewline).filter { $0.contains("userauth-request for user") && $0.contains(" method \(method) ") }.count
    }

    /// SSH clients that reached the server and introduced themselves. A test server's readiness probe
    /// connects and says nothing, so it is not one.
    private static func clients(_ log: String) -> Int {
        log.split(whereSeparator: \.isNewline).filter { $0.contains("Remote protocol version") }.count
    }

    private static func agreedKeyExchanges(_ log: String) -> [String] {
        log.split(whereSeparator: \.isNewline).compactMap { line in
            line.range(of: "kex: algorithm: ").flatMap { line[$0.upperBound...].split(separator: " ").first.map(String.init) }
        }
    }

    private func waitForLog(_ url: URL, containing text: String, after offset: Int = 0) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while try !String(Self.text(url).dropFirst(offset)).contains(text) {
            guard ContinuousClock.now < deadline else { return XCTFail("The server must have logged \"\(text)\": \(try Self.text(url))") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// One line a run's log can be searched for. Fingerprints are shortened; no key material is printed.
    private static func record(_ text: String) { print("[composite-evidence] " + text) }
}

private extension String {
    /// Keeps enough of a fingerprint to tell two apart.
    var redactingFingerprints: String {
        var result = self
        while let match = result.range(of: #"SHA256:[A-Za-z0-9+/]{12,}"#, options: .regularExpression) {
            result.replaceSubrange(match, with: "SHA256~" + result[match].dropFirst(7).prefix(6) + "…")
        }
        return result
    }
}

private struct MissingPrerequisite: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = "The OpenSSH 10.6p2 suite was requested, but " + description }
}

/// The launcher's fixture, for a run that asked for the pinned suite.
private struct Suite {
    let directory: String
    let port: Int
    let jumpPort: Int
    let username: String
    let policy: String
    var files: String { directory + "/files" }

    init() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let suite = OpenSSHTools.suite else {
            throw XCTSkip("Run REMOTEFILES_OPENSSH_SUITE=10.6p2 scripts/test-openssh.sh for the matched OpenSSH 10.6p2 fixture.")
        }
        guard suite == "10.6p2" else { throw MissingPrerequisite("REMOTEFILES_OPENSSH_SUITE is \(suite).") }
        guard let directory = environment["REMOTEFILES_SFTP_FIXTURE"], let port = Int(environment["REMOTEFILES_SFTP_PORT"] ?? ""),
              let jumpPort = Int(environment["REMOTEFILES_SFTP_JUMP_PORT"] ?? ""), let username = environment["REMOTEFILES_SFTP_USER"],
              let policy = environment["REMOTEFILES_TEST_USER_AUTH"] else {
            throw MissingPrerequisite("the fixture was not started by scripts/test-openssh.sh.")
        }
        self.directory = directory; self.port = port; self.jumpPort = jumpPort; self.username = username; self.policy = policy
        for tool in [OpenSSHTools.sshd, OpenSSHTools.keygen] {
            guard FileManager.default.isExecutableFile(atPath: tool) else { throw MissingPrerequisite("\(tool) is missing.") }
        }
        let version = try Self.run(OpenSSHTools.sshd, ["-V"])
        guard (version.error + version.output).hasPrefix("OpenSSH_10.6p2,") else {
            throw MissingPrerequisite("\(OpenSSHTools.sshd) reports \(version.error + version.output)")
        }
        for name in ["composite-plain", "composite-plain.pub", "composite-rounds-16", "composite-encrypted", "unsupported", "composite-jump", "composite-unauthorised", "composite_authorized_keys",
                     "host-pinned.pub", "jump-host-pinned.pub", "jump_config"] {
            guard FileManager.default.fileExists(atPath: path(name)) else { throw MissingPrerequisite("the fixture has no \(name).") }
        }
    }

    /// The previous release's `sshd`, for the tests that need one. They skip in a run that did not ask for it.
    func previousSSHD() throws -> String {
        guard let sshd = OpenSSHTools.previousSSHD else {
            throw XCTSkip("Add REMOTEFILES_OPENSSH_PREVIOUS=10.5p1 for the release before the suite's.")
        }
        for name in ["superseded-plain", "superseded-encrypted"] where !FileManager.default.fileExists(atPath: path(name)) {
            throw MissingPrerequisite("the fixture has no \(name).")
        }
        return sshd
    }

    func path(_ name: String) -> String { directory + "/" + name }
    func text(_ name: String) throws -> String { try String(contentsOfFile: path(name), encoding: .utf8) }

    /// The key type and base64 blob of a `.pub` file, without its comment.
    func publicLine(_ name: String) throws -> String {
        try text(name + ".pub").split(separator: " ").prefix(2).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The fingerprint this release's `ssh-keygen` reports now, which is also what the launcher recorded.
    func fingerprint(_ name: String) throws -> String {
        let result = try Self.run(OpenSSHTools.keygen, ["-l", "-E", "sha256", "-f", path(name + ".pub")])
        guard result.status == 0, let fingerprint = result.output.split(separator: " ").dropFirst().first.map(String.init) else {
            throw MissingPrerequisite("ssh-keygen could not fingerprint \(name): \(result.error)")
        }
        if let recorded = try? text(name + ".fingerprint") {
            XCTAssertEqual(recorded.split(separator: " ").dropFirst().first.map(String.init), fingerprint)
        }
        return fingerprint
    }

    func write(_ text: String, named name: String) throws -> String {
        try Data(text.utf8).write(to: URL(fileURLWithPath: path(name)))
        return path(name)
    }

    func folder(_ name: String) throws -> String {
        let folder = path(name + "-" + UUID().uuidString)
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return folder
    }

    /// A copy of the launcher's destination configuration with every line for one keyword removed, so that
    /// keyword is at the release's default rather than at a value this test chose.
    func configuration(without keyword: String) throws -> String {
        let name = "sshd_config.without-\(keyword)-\(UUID().uuidString)"
        let kept = try text("sshd_config").split(separator: "\n", omittingEmptySubsequences: false).filter { line in
            line.split(separator: " ").first?.lowercased() != keyword.lowercased()
        }
        _ = try write(kept.joined(separator: "\n"), named: name)
        return name
    }

    /// What `sshd -T` says applies to the fixture's user, keyed by lower-cased keyword.
    func effectivePolicy(config: String, options: [String] = []) throws -> [String: String] {
        try Self.policy(["-T", "-f", path(config), "-C", "user=\(username),host=localhost,addr=127.0.0.1"] + options.flatMap { ["-o", $0] })
    }

    /// A keyword's value with no configuration at all.
    func releaseDefault(_ keyword: String) throws -> String {
        let empty = try write("", named: "sshd_config.empty")
        return try XCTUnwrap(Self.policy(["-T", "-f", empty, "-h", path("host")])[keyword])
    }

    private static func policy(_ arguments: [String]) throws -> [String: String] {
        let result = try run(OpenSSHTools.sshd, arguments)
        guard result.status == 0 else { throw MissingPrerequisite("sshd -T failed: \(result.error)") }
        var values: [String: String] = [:]
        for line in result.output.split(separator: "\n") {
            let fields = line.split(separator: " ", maxSplits: 1)
            if fields.count == 2, values[fields[0].lowercased()] == nil { values[fields[0].lowercased()] = String(fields[1]) }
        }
        return values
    }

    static func run(_ tool: String, _ arguments: [String], input: URL? = nil) throws -> (status: Int32, output: String, error: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let output = Pipe(), error = Pipe()
        process.standardOutput = output; process.standardError = error
        process.standardInput = try input.map { try FileHandle(forReadingFrom: $0) } ?? FileHandle.nullDevice
        try process.run()
        let out = output.fileHandleForReading.readDataToEndOfFile(), err = error.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: out, as: UTF8.self), String(decoding: err, as: UTF8.self))
    }
}

/// Stores of the app's own types, with the composite importer switched on as only a test can.
private struct Stores {
    let suite: Suite
    let secrets: CompositeFixtureSecrets
    let identities: IdentityStore
    let metadata: MetadataStore
    let trust: HostTrustStore

    init(suite: Suite) throws {
        self.suite = suite
        let folder = URL(fileURLWithPath: suite.directory).appendingPathComponent("composite-" + UUID().uuidString)
        let secrets = CompositeFixtureSecrets()
        self.secrets = secrets
        identities = IdentityStore(secretStore: secrets, experimentalCompositeIdentities: true)
        metadata = try MetadataStore(fileURL: folder.appendingPathComponent("metadata.json"))
        trust = try HostTrustStore(fileURL: folder.appendingPathComponent("trust.json"))
    }

    func importIdentity(_ file: String, passphrase: String? = nil) async throws -> IdentityMetadata {
        try await identities.importKey(name: file, openSSH: suite.text(file), passphrase: passphrase)
    }

    /// Saves a connection that uses `identity`, optionally through a bastion with its own identity. Other
    /// identities can be saved beside it; a connection must still use only the ones it names.
    func profile(identity: IdentityMetadata, port: Int, jump: (identity: IdentityMetadata, port: Int)? = nil,
                 alsoHolding others: [IdentityMetadata] = []) async throws -> ConnectionProfile {
        var profile = ConnectionProfile(name: "OpenSSH 10.6p2 fixture", host: "127.0.0.1", port: port, username: suite.username,
                                        identityID: identity.id, startingDirectory: suite.files)
        if let jump { profile.jumpHost = JumpHost(host: "127.0.0.1", port: jump.port, username: suite.username, identityID: jump.identity.id) }
        var value = AppMetadata()
        value.identities = [identity] + (jump.map { [$0.identity] } ?? []) + others
        value.connections = [profile]
        try await metadata.save(value)
        return profile
    }

    /// Trusts a host key the launcher derived from the private half, never one a listener presented.
    func pin(_ file: String = "host-pinned.pub", port: Int, via jumpHost: HostEndpoint? = nil) async throws {
        let details = try HostKeyDetails(publicKey: NIOSSHPublicKey(openSSHPublicKey: try suite.text(file)))
        try await trust.trustUnknown(endpoint: HostEndpoint(host: "127.0.0.1", port: port, via: jumpHost), key: details)
    }

    func service() -> SFTPRemoteFileService {
        SFTPRemoteFileService(identityStore: identities, trustStore: trust, metadataStore: metadata, timeoutSeconds: 60)
    }
}

/// Stands where the installer would. It connects to nothing and writes nothing.
private actor NonWritingInstaller: PublicKeyInstalling {
    private(set) var requests: [PublicKeyInstallationRequest] = []
    func install(_ request: PublicKeyInstallationRequest, password: String) async throws -> PublicKeyInstallationResult {
        requests.append(request)
        return .alreadyInstalled
    }
    func cancelAll() {}
}

/// OpenSSH's detached signature file (PROTOCOL.sshsig), enough of it to exchange signatures with `ssh-keygen -Y`.
private struct SSHSignatureFile {
    struct Malformed: Error {}
    var publicKey: Data
    var namespace: String
    var hashAlgorithm: String
    var signature: Data

    init(publicKey: Data, namespace: String, hashAlgorithm: String, signature: Data) {
        self.publicKey = publicKey; self.namespace = namespace; self.hashAlgorithm = hashAlgorithm; self.signature = signature
    }

    init(armored: String) throws {
        let lines = armored.split(whereSeparator: \.isNewline).map(String.init)
        guard lines.first == "-----BEGIN SSH SIGNATURE-----", lines.last == "-----END SSH SIGNATURE-----",
              let bytes = Data(base64Encoded: lines.dropFirst().dropLast().joined()) else { throw Malformed() }
        var buffer = ByteBuffer(data: bytes)
        guard buffer.readString(length: 6) == "SSHSIG", buffer.readInteger(as: UInt32.self) == 1,
              let publicKey = Self.field(&buffer), let namespace = Self.field(&buffer), let reserved = Self.field(&buffer), reserved.isEmpty,
              let hashAlgorithm = Self.field(&buffer), let signature = Self.field(&buffer), buffer.readableBytes == 0 else {
            throw Malformed()
        }
        self.publicKey = publicKey; self.namespace = String(decoding: namespace, as: UTF8.self)
        self.hashAlgorithm = String(decoding: hashAlgorithm, as: UTF8.self); self.signature = signature
    }

    /// What is signed in place of the message itself.
    func signedData(for message: Data) -> Data {
        var buffer = ByteBuffer()
        buffer.writeString("SSHSIG")
        for field in [Data(namespace.utf8), Data(), Data(hashAlgorithm.utf8), Data(SHA512.hash(data: message))] { Self.write(field, to: &buffer) }
        return Data(buffer.readableBytesView)
    }

    var armored: String {
        var buffer = ByteBuffer()
        buffer.writeString("SSHSIG"); buffer.writeInteger(UInt32(1))
        for field in [publicKey, Data(namespace.utf8), Data(), Data(hashAlgorithm.utf8), signature] { Self.write(field, to: &buffer) }
        let encoded = Data(buffer.readableBytesView).base64EncodedString()
        var lines = ["-----BEGIN SSH SIGNATURE-----"]
        var rest = Substring(encoded)
        while !rest.isEmpty { lines.append(String(rest.prefix(70))); rest = rest.dropFirst(70) }
        return (lines + ["-----END SSH SIGNATURE-----"]).joined(separator: "\n") + "\n"
    }

    private static func field(_ buffer: inout ByteBuffer) -> Data? {
        guard let length = buffer.readInteger(as: UInt32.self), let bytes = buffer.readBytes(length: Int(length)) else { return nil }
        return Data(bytes)
    }

    private static func write(_ field: Data, to buffer: inout ByteBuffer) {
        buffer.writeInteger(UInt32(field.count)); buffer.writeBytes(field)
    }
}
#endif
