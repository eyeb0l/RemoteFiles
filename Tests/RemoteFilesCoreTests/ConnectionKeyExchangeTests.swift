import XCTest
import Foundation
@testable import RemoteFilesCore

/// The model behind Connection Details and Require Post-Quantum Key Exchange. `SFTPIntegrationTests` checks
/// what is reported against the server's own log, and `OfferedAlgorithmsTests` what is offered.
final class ConnectionKeyExchangeTests: XCTestCase {
    func testConnectionsSavedBeforeTheOptionDoNotRequireIt() throws {
        let older = #"""
        {"id":"\#(UUID().uuidString)","name":"Old","host":"files.example","port":22,"username":"iris",
         "identityID":"\#(UUID().uuidString)","startingDirectory":".","usesTailscale":false}
        """#
        let profile = try JSONDecoder().decode(ConnectionProfile.self, from: Data(older.utf8))
        XCTAssertEqual(profile.authMethod, .sshKey)
        XCTAssertEqual(profile.identityIDs, [try XCTUnwrap(profile.identityID)])
        XCTAssertFalse(profile.requiresPostQuantumKeyExchange)
        XCTAssertNil(profile.jumpHost)

        var required = profile; required.requiresPostQuantumKeyExchange = true
        required.jumpHost = JumpHost(host: "bastion.example", username: "iris", identityID: UUID())
        XCTAssertEqual(try JSONDecoder().decode(ConnectionProfile.self, from: JSONEncoder().encode(required)), required)
    }

    func testSessionMethodsSaveNoKeyAndKeepJumpIdentitySeparate() throws {
        let hop = JumpHost(host: "jump.example", username: "jump", identityID: UUID())
        for method in [ConnectionAuthMethod.password, .keyboardInteractive] {
            let profile = ConnectionProfile(name: "Files", host: "files.example", username: "reader", authMethod: method, jumpHost: hop)
            XCTAssertTrue(profile.hasValidSSHEndpoints)
            XCTAssertEqual(profile.identityIDs, [hop.identityID])
            let data = try JSONEncoder().encode(profile)
            XCTAssertNil(try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])["identityID"])
            XCTAssertEqual(try JSONDecoder().decode(ConnectionProfile.self, from: data), profile)
        }
        XCTAssertFalse(ConnectionProfile(name: "Files", host: "files.example", username: "reader").hasValidSSHEndpoints)
    }

    /// Installing a key from a connection keeps its requirement while the target is that server, however its
    /// name is capitalised or spaced, and only then.
    func testKeyInstallationKeepsTheRequirementForTheSameServer() {
        var profile = ConnectionProfile(name: "Files", host: "Files.Example", port: 2222, username: "iris", identityID: UUID(),
                                        requiresPostQuantumKeyExchange: true)
        XCTAssertTrue(profile.requiresPostQuantumKeyExchange(installingTo: "Files.Example", port: 2222))
        XCTAssertTrue(profile.requiresPostQuantumKeyExchange(installingTo: "files.example", port: 2222))
        XCTAssertTrue(profile.requiresPostQuantumKeyExchange(installingTo: "  FILES.EXAMPLE ", port: 2222))
        XCTAssertFalse(profile.requiresPostQuantumKeyExchange(installingTo: "other.example", port: 2222))
        XCTAssertFalse(profile.requiresPostQuantumKeyExchange(installingTo: "files.example", port: 22))
        profile.requiresPostQuantumKeyExchange = false
        XCTAssertFalse(profile.requiresPostQuantumKeyExchange(installingTo: "files.example", port: 2222))
    }

    func testEveryHopMustBePostQuantum() {
        XCTAssertTrue(ConnectionKeyExchange(destination: "mlkem768x25519-sha256").isPostQuantum)
        XCTAssertTrue(ConnectionKeyExchange(destination: "sntrup761x25519-sha512@openssh.com", jumpHost: "mlkem768x25519-sha256").isPostQuantum)
        XCTAssertFalse(ConnectionKeyExchange(destination: "curve25519-sha256").isPostQuantum)
        XCTAssertFalse(ConnectionKeyExchange(destination: "mlkem768x25519-sha256", jumpHost: "curve25519-sha256").isPostQuantum)
        XCTAssertFalse(ConnectionKeyExchange(destination: "ecdh-sha2-nistp256", jumpHost: "mlkem768x25519-sha256").isPostQuantum)
    }

    func testAlgorithmsHaveReadableNames() {
        XCTAssertEqual(KeyExchangeAlgorithm.displayName("mlkem768x25519-sha256"), "ML-KEM-768 with X25519")
        XCTAssertEqual(KeyExchangeAlgorithm.displayName("sntrup761x25519-sha512"), "Streamlined NTRU Prime with X25519")
        XCTAssertEqual(KeyExchangeAlgorithm.displayName("sntrup761x25519-sha512@openssh.com"), "Streamlined NTRU Prime with X25519")
        XCTAssertEqual(KeyExchangeAlgorithm.displayName("curve25519-sha256@libssh.org"), "Curve25519")
        XCTAssertEqual(KeyExchangeAlgorithm.displayName("ecdh-sha2-nistp384"), "ECDH P-384")
        XCTAssertEqual(KeyExchangeAlgorithm.displayName("diffie-hellman-group14-sha256"), "diffie-hellman-group14-sha256",
                       "An unlisted algorithm keeps its own name")
        for name in KeyExchangeAlgorithm.postQuantumNames {
            XCTAssertNotEqual(KeyExchangeAlgorithm.displayName(name), name, "\(name) needs a readable name")
        }
    }
}
