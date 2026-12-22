import XCTest
import Foundation
import Crypto
import NIOCore
@testable import NIOSSH
@testable import Citadel

/// The ML-DSA-44 provider and the `ssh-mldsa44-ed25519` wire contract, checked against published
/// vectors before anything imports or offers such a key. Signing is randomised, so signatures are
/// never compared with a vector: the vectors' own signatures must verify, and fresh ones must verify
/// and be rejected once any part of the contract is broken.
final class CompositeSignatureVectorTests: XCTestCase {
    // MARK: Provider (BoringSSL ML-DSA-44 through Citadel's adapter)

    func testMLDSA44SeedExpandsToTheRFC10073PublicKey() throws {
        let vector = RFC10073Vectors.mldsa44
        XCTAssertEqual(vector.seed.count, 32); XCTAssertEqual(vector.publicKey.count, 1312)
        let key = try vector.seed.withUnsafeBytes { try MLDSA44.PrivateKey(seed: $0) }
        XCTAssertEqual(key.publicKey.rawRepresentation, vector.publicKey)
        XCTAssertEqual(try MLDSA44.PublicKey(rawRepresentation: vector.publicKey), key.publicKey)
    }

    /// The known-answer check for a non-empty context: a signature another implementation made.
    func testMLDSA44VerifiesRFC10073SignaturesOnlyUnderTheirOwnContext() throws {
        let vector = RFC10073Vectors.mldsa44
        let key = try MLDSA44.PublicKey(rawRepresentation: vector.publicKey)
        let message = RFC10073Vectors.message, context = RFC10073Vectors.context
        XCTAssertEqual(vector.signature.count, 2420); XCTAssertEqual(vector.signatureWithContext.count, 2420)
        XCTAssertTrue(verify(key, vector.signature, message, context: []))
        XCTAssertTrue(verify(key, vector.signatureWithContext, message, context: context))
        XCTAssertFalse(verify(key, vector.signature, message, context: context), "An empty-context signature under a context")
        XCTAssertFalse(verify(key, vector.signatureWithContext, message, context: []), "A context signature under no context")
        XCTAssertFalse(verify(key, vector.signatureWithContext, message, context: Array(context.dropLast())))
        XCTAssertFalse(verify(key, vector.signatureWithContext, message + [0], context: context))
        for index in [0, 31, 32, 1209, 2419] {
            var altered = vector.signatureWithContext; altered[index] ^= 0x01
            XCTAssertFalse(verify(key, altered, message, context: context), "A signature altered at byte \(index)")
        }
        XCTAssertFalse(verify(key, vector.signature.dropLast(), message, context: []))
        XCTAssertFalse(verify(key, vector.signature + [0], message, context: []))
    }

    func testMLDSA44RandomisedSignaturesVerifyAndBindMessageContextAndKey() throws {
        let vector = RFC10073Vectors.mldsa44
        let key = try vector.seed.withUnsafeBytes { try MLDSA44.PrivateKey(seed: $0) }
        let message = Data("session-bound payload".utf8), context = Array("a non-empty context".utf8)
        let first = try sign(key, message, context: context), second = try sign(key, message, context: context)
        XCTAssertEqual(first.count, 2420)
        XCTAssertNotEqual(first, second, "Signing is hedged with the provider's randomness")
        for signature in [first, second] {
            XCTAssertTrue(verify(key.publicKey, signature, message, context: context))
            XCTAssertFalse(verify(key.publicKey, signature, message, context: []))
            XCTAssertFalse(verify(key.publicKey, signature, message + [1], context: context))
        }
        var otherSeed = vector.seed; otherSeed[0] ^= 0x80
        let other = try otherSeed.withUnsafeBytes { try MLDSA44.PrivateKey(seed: $0) }
        XCTAssertNotEqual(other.publicKey, key.publicKey)
        XCTAssertFalse(verify(other.publicKey, first, message, context: context))
        // The longest context FIPS 204 allows, and one byte more.
        let longest = [UInt8](repeating: 0x5A, count: 255)
        XCTAssertTrue(verify(key.publicKey, try sign(key, message, context: longest), message, context: longest))
        XCTAssertThrowsError(try sign(key, message, context: longest + [0])) { XCTAssertEqual($0 as? MLDSA44.Failure, .invalidContext) }
    }

    func testMLDSA44RefusesSeedsAndPublicKeysOfTheWrongSize() {
        for count in [0, 31, 33, 64] {
            XCTAssertThrowsError(try Data(count: count).withUnsafeBytes { try MLDSA44.PrivateKey(seed: $0) }, "\(count)-byte seed")
        }
        for count in [0, 1311, 1313, 1344] {
            XCTAssertThrowsError(try MLDSA44.PublicKey(rawRepresentation: Data(count: count)), "\(count)-byte public key")
        }
    }

    // MARK: Composite scheme (RFC 10073; draft-ietf-sshm-composite-sigs-01 section 4)

    /// RFC 10073 Appendix D gives SHA-512 of the bytes 00...09 and how M' is assembled around it.
    func testMessageRepresentativeIsPrefixLabelContextLengthContextAndSHA512() throws {
        let message = Data([0, 1, 2, 3, 4, 5, 6, 7, 8, 9])
        let prefix = "436f6d706f73697465416c676f726974686d5369676e61747572657332303235"
        let digest = "0f89ee1fcb7b0a4f7809d1267a029719004c5a5e5ec323a7c3523a20974f9a3f"
            + "202f56fadba4cd9e8d654ab9f2e96dc5c795ea176fa20ede8d854c342f903533"
        let label = Data("COMPSIG-MLDSA44-Ed25519-SHA512".utf8).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(hex(try MLDSA44Ed25519.messageRepresentative(for: message)), prefix + label + "00" + digest)
        XCTAssertEqual(hex(try MLDSA44Ed25519.messageRepresentative(for: message, context: [8, 0x13, 6, 0x12, 5, 0x16, 0x26, 0x23])),
                       prefix + label + "08" + "0813061205162623" + digest)
        XCTAssertEqual(try MLDSA44Ed25519.messageRepresentative(for: message).count, 32 + 30 + 1 + 64)
        XCTAssertThrowsError(try MLDSA44Ed25519.messageRepresentative(for: message, context: [UInt8](repeating: 0, count: 256)))
    }

    func testCompositeSeedsDeriveTheRFC10073PublicKeyInMLDSAThenEd25519Order() throws {
        let vector = RFC10073Vectors.composite
        XCTAssertEqual(vector.seed.count, 64); XCTAssertEqual(vector.publicKey.count, 1344)
        let key = try vector.seed.withUnsafeBytes { try MLDSA44Ed25519PrivateKey(seeds: $0) }
        XCTAssertEqual(key.compositePublicKey.rawRepresentation, vector.publicKey)
        // The same seeds the other way round are a different key, not an accepted variant.
        let swapped = Data(vector.seed.suffix(32) + vector.seed.prefix(32))
        let other = try swapped.withUnsafeBytes { try MLDSA44Ed25519PrivateKey(seeds: $0) }
        XCTAssertNotEqual(other.compositePublicKey.rawRepresentation, vector.publicKey)
        for count in [0, 32, 63, 65] {
            XCTAssertThrowsError(try Data(count: count).withUnsafeBytes { try MLDSA44Ed25519PrivateKey(seeds: $0) })
        }
    }

    func testCompositeVerifiesRFC10073SignaturesOnlyUnderTheirOwnContext() throws {
        let vector = RFC10073Vectors.composite
        let key = try MLDSA44Ed25519PublicKey(rawRepresentation: vector.publicKey)
        let plain = try MLDSA44Ed25519Signature(rawRepresentation: vector.signature)
        let contextual = try MLDSA44Ed25519Signature(rawRepresentation: vector.signatureWithContext)
        let message = RFC10073Vectors.message, context = RFC10073Vectors.context
        XCTAssertTrue(key.isValidSignature(plain, for: message, context: []))
        XCTAssertTrue(key.isValidSignature(plain, for: message), "SSH's empty context is the public entry point")
        XCTAssertTrue(key.isValidSignature(contextual, for: message, context: context))
        XCTAssertFalse(key.isValidSignature(contextual, for: message, context: []))
        XCTAssertFalse(key.isValidSignature(plain, for: message, context: context))
        XCTAssertFalse(key.isValidSignature(plain, for: message + [0]))
    }

    /// A composite signature is the ML-DSA-44 half then the Ed25519 half, and each half alone must fail it.
    func testCompositeRejectsEachAlteredHalfSwappedHalvesAndOtherKeys() throws {
        let vector = RFC10073Vectors.composite
        let key = try vector.seed.withUnsafeBytes { try MLDSA44Ed25519PrivateKey(seeds: $0) }
        let publicKey = key.compositePublicKey
        let message = Data("string session identifier || userauth request".utf8)
        let signature = try key.signature(for: message, context: [])
        XCTAssertEqual(signature.rawRepresentation.count, 2484)
        XCTAssertTrue(publicKey.isValidSignature(signature, for: message))
        XCTAssertNotEqual(try key.signature(for: message, context: []).rawRepresentation, signature.rawRepresentation)
        for index in [0, 2419] {
            var altered = signature.rawRepresentation; altered[index] ^= 0x01
            XCTAssertFalse(publicKey.isValidSignature(try MLDSA44Ed25519Signature(rawRepresentation: altered), for: message),
                           "The ML-DSA half altered at byte \(index), with a valid Ed25519 half")
        }
        for index in [2420, 2483] {
            var altered = signature.rawRepresentation; altered[index] ^= 0x01
            XCTAssertFalse(publicKey.isValidSignature(try MLDSA44Ed25519Signature(rawRepresentation: altered), for: message),
                           "The Ed25519 half altered at byte \(index), with a valid ML-DSA half")
        }
        let swapped = Data(signature.rawRepresentation.suffix(64) + signature.rawRepresentation.prefix(2420))
        XCTAssertFalse(publicKey.isValidSignature(try MLDSA44Ed25519Signature(rawRepresentation: swapped), for: message))
        // Each half is valid for its own component key over M', and worthless without the other.
        let representative = try MLDSA44Ed25519.messageRepresentative(for: message)
        let ed25519 = try Curve25519.Signing.PublicKey(rawRepresentation: publicKey.rawRepresentation.suffix(32))
        XCTAssertTrue(ed25519.isValidSignature(signature.rawRepresentation.suffix(64), for: representative))
        XCTAssertFalse(ed25519.isValidSignature(signature.rawRepresentation.suffix(64), for: message), "No signature over M itself")
        XCTAssertTrue(verify(publicKey.mldsa, signature.rawRepresentation.prefix(2420), Data(representative), context: MLDSA44Ed25519.label))
        XCTAssertFalse(verify(publicKey.mldsa, signature.rawRepresentation.prefix(2420), Data(representative), context: []),
                       "The ML-DSA context is the label, never empty")
        // A public key with its components the other way round is not a key at all.
        let reordered = Data(publicKey.rawRepresentation.suffix(32) + publicKey.rawRepresentation.prefix(1312))
        if let other = try? MLDSA44Ed25519PublicKey(rawRepresentation: reordered) {
            XCTAssertFalse(other.isValidSignature(signature, for: message))
        }
        var otherSeeds = vector.seed; otherSeeds[63] ^= 0x01
        let stranger = try otherSeeds.withUnsafeBytes { try MLDSA44Ed25519PrivateKey(seeds: $0) }
        XCTAssertEqual(stranger.compositePublicKey.mldsa, publicKey.mldsa, "Only the Ed25519 seed differs")
        XCTAssertFalse(stranger.compositePublicKey.isValidSignature(signature, for: message))
        XCTAssertFalse(publicKey.isValidSignature(try stranger.signature(for: message, context: []), for: message))
    }

    // MARK: SSH encodings

    func testPublicKeyBlobIsTheNameAndOneStringOf1344Bytes() throws {
        let vector = RFC10073Vectors.composite
        let key = try MLDSA44Ed25519PublicKey(rawRepresentation: vector.publicKey)
        var buffer = ByteBuffer()
        XCTAssertEqual(key.write(to: &buffer), 4 + 1344)
        XCTAssertEqual(Data(buffer.readableBytesView), sshString(vector.publicKey))
        let blob = sshString(Data("ssh-mldsa44-ed25519".utf8)) + sshString(vector.publicKey)
        XCTAssertEqual(blob.count, 1371)
        XCTAssertEqual(try MLDSA44Ed25519PublicKey(sshWireRepresentation: blob), key)
        // NIOSSH writes the name itself, once, and fingerprints hash this whole blob.
        let nio = NIOSSHPublicKey(backingKey: .custom(key))
        var wire = ByteBuffer(); nio.write(to: &wire)
        XCTAssertEqual(Data(wire.readableBytesView), blob)
        XCTAssertEqual(String(openSSHPublicKey: nio), "ssh-mldsa44-ed25519 " + blob.base64EncodedString())
        XCTAssertThrowsError(try MLDSA44Ed25519PublicKey(sshWireRepresentation: blob + [0]), "Trailing byte")
        XCTAssertThrowsError(try MLDSA44Ed25519PublicKey(sshWireRepresentation: blob.dropLast()), "Truncated")
        XCTAssertThrowsError(try MLDSA44Ed25519PublicKey(sshWireRepresentation:
            sshString(Data("ssh-mldsa44-ed25519@openssh.com".utf8)) + sshString(vector.publicKey)), "The OpenSSH 10.4/10.5 name")
        XCTAssertThrowsError(try MLDSA44Ed25519PublicKey(sshWireRepresentation:
            sshString(Data("ssh-mldsa44-ed25519".utf8)) + sshString(vector.publicKey.prefix(1312)) + sshString(vector.publicKey.suffix(32))),
                             "Two strings, not one")
        for count in [0, 32, 1312, 1343, 1345] {
            XCTAssertThrowsError(try MLDSA44Ed25519PublicKey(rawRepresentation: Data(count: count)), "\(count)-byte key")
        }
    }

    func testSignatureBlobIsTheNameAndOneStringOf2484Bytes() throws {
        let vector = RFC10073Vectors.composite
        let signature = try MLDSA44Ed25519Signature(rawRepresentation: vector.signature)
        var buffer = ByteBuffer()
        XCTAssertEqual(signature.write(to: &buffer), 4 + 2484)
        let blob = sshString(Data("ssh-mldsa44-ed25519".utf8)) + sshString(vector.signature)
        XCTAssertEqual(blob.count, 4 + 19 + 4 + 2484)
        XCTAssertEqual(try MLDSA44Ed25519Signature(sshWireRepresentation: blob).rawRepresentation, vector.signature)
        var wire = ByteBuffer()
        wire.writeSSHSignature(NIOSSHSignature(backingSignature: .custom(signature)))
        XCTAssertEqual(Data(wire.readableBytesView), blob, "NIOSSH writes the name once, then the single string")
        XCTAssertThrowsError(try MLDSA44Ed25519Signature(sshWireRepresentation: blob + [0]), "Trailing byte")
        XCTAssertThrowsError(try MLDSA44Ed25519Signature(sshWireRepresentation: blob.dropLast()), "Truncated")
        XCTAssertThrowsError(try MLDSA44Ed25519Signature(sshWireRepresentation:
            sshString(Data("ssh-mldsa44-ed25519@openssh.com".utf8)) + sshString(vector.signature)))
        XCTAssertThrowsError(try MLDSA44Ed25519Signature(sshWireRepresentation:
            sshString(Data("ssh-ed25519".utf8)) + sshString(vector.signature.suffix(64))), "A component signature alone")
        XCTAssertThrowsError(try MLDSA44Ed25519Signature(sshWireRepresentation:
            sshString(Data("ssh-mldsa44-ed25519".utf8)) + sshString(vector.signature.prefix(2420)) + sshString(vector.signature.suffix(64))),
                             "Two strings, not one")
        for count in [0, 64, 2420, 2483, 2485] {
            XCTAssertThrowsError(try MLDSA44Ed25519Signature(rawRepresentation: Data(count: count)), "\(count)-byte signature")
        }
        // Another key type's signature is never a composite one.
        let key = try MLDSA44Ed25519PublicKey(rawRepresentation: vector.publicKey)
        XCTAssertFalse(key.isValidSignature(RSASHA512Signature(rawRepresentation: vector.signature), for: RFC10073Vectors.message))
    }

    /// The user-authentication signature covers NIOSSH's whole payload, which starts with the session
    /// identifier: the same request under another session, user or key does not verify.
    func testUserAuthenticationSignatureIsBoundToTheSessionUserAndKey() throws {
        let key = try RFC10073Vectors.composite.seed.withUnsafeBytes { try MLDSA44Ed25519PrivateKey(seeds: $0) }
        let nioKey = NIOSSHPrivateKey(custom: key)
        func payload(session: UInt8, user: String = "fixture") -> UserAuthSignablePayload {
            UserAuthSignablePayload(sessionIdentifier: ByteBuffer(repeating: session, count: 32), userName: user,
                                    serviceName: "ssh-connection", publicKey: nioKey.publicKey)
        }
        let signed = payload(session: 0xA1)
        // What is signed: string session id, 50, user, service, "publickey", TRUE, the algorithm, the key blob.
        var expected = ByteBuffer()
        expected.writeInteger(UInt32(32)); expected.writeRepeatingByte(0xA1, count: 32)
        expected.writeInteger(UInt8(50))
        for field in ["fixture", "ssh-connection", "publickey"] { expected.writeInteger(UInt32(field.utf8.count)); expected.writeString(field) }
        expected.writeInteger(UInt8(1))
        expected.writeInteger(UInt32(19)); expected.writeString("ssh-mldsa44-ed25519")
        expected.writeInteger(UInt32(1371)); expected.writeInteger(UInt32(19)); expected.writeString("ssh-mldsa44-ed25519")
        expected.writeInteger(UInt32(1344)); expected.writeBytes(key.compositePublicKey.rawRepresentation)
        XCTAssertEqual(signed.bytes, expected)

        let signature = try nioKey.sign(signed)
        XCTAssertTrue(nioKey.publicKey.isValidSignature(signature, for: signed))
        XCTAssertFalse(nioKey.publicKey.isValidSignature(signature, for: payload(session: 0xA2)), "Another session")
        XCTAssertFalse(nioKey.publicKey.isValidSignature(signature, for: payload(session: 0xA1, user: "other")), "Another user")
        // The composite scheme signs M' = ... || SHA-512(payload), with no further hashing of its own.
        guard case .custom(let custom) = signature.backingSignature, let composite = custom as? MLDSA44Ed25519Signature else {
            return XCTFail("NIOSSH carries the custom signature unchanged")
        }
        let representative = try MLDSA44Ed25519.messageRepresentative(for: Data(signed.bytes.readableBytesView))
        let ed25519 = try Curve25519.Signing.PublicKey(rawRepresentation: key.compositePublicKey.rawRepresentation.suffix(32))
        XCTAssertTrue(ed25519.isValidSignature(composite.rawRepresentation.suffix(64), for: representative))
        XCTAssertTrue(verify(key.compositePublicKey.mldsa, composite.rawRepresentation.prefix(2420), Data(representative),
                             context: MLDSA44Ed25519.label))
        // An ordinary Ed25519 key holding the same seed is a different SSH key and signs something else.
        let plain = NIOSSHPrivateKey(ed25519Key: key.ed25519)
        XCTAssertNotEqual(plain.publicKey, nioKey.publicKey)
        XCTAssertFalse(plain.publicKey.isValidSignature(signature, for: signed))
        XCTAssertFalse(nioKey.publicKey.isValidSignature(try plain.sign(signed), for: signed))
    }

    // MARK: Helpers

    private func sign(_ key: MLDSA44.PrivateKey, _ message: Data, context: [UInt8]) throws -> Data {
        try message.withUnsafeBytes { message in try context.withUnsafeBytes { try key.signature(for: message, context: $0) } }
    }

    private func verify(_ key: MLDSA44.PublicKey, _ signature: Data, _ message: Data, context: [UInt8]) -> Bool {
        Data(signature).withUnsafeBytes { signature in
            message.withUnsafeBytes { message in context.withUnsafeBytes { key.isValidSignature(signature, for: message, context: $0) } }
        }
    }

    private func sshString(_ bytes: Data) -> Data { withUnsafeBytes(of: UInt32(bytes.count).bigEndian) { Data($0) } + bytes }
    private func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
}
