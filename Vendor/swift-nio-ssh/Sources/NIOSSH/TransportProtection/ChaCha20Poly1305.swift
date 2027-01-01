// Local addition to the vendored SwiftNIO SSH. See UPSTREAM.md.

import CCryptoBoringSSL
import Crypto
import Foundation
import NIOCore

/// OpenSSH PROTOCOL.chacha20poly1305. CryptoKit's combined ChaChaPoly uses a different
/// authentication transcript. Here Poly1305 covers exactly the encrypted length and body.
final class ChaCha20Poly1305OpenSSHTransportProtection: NIOSSHTransportProtection {
    static let cipherName = "chacha20-poly1305@openssh.com"
    static let macNames: [String] = []
    static let cipherBlockSize = 8
    let macBytes = 16

    static func keySizes(forMac mac: String?) throws -> ExpectedKeySizes {
        .init(ivSize: 0, encryptionKeySize: 64, macKeySize: 0)
    }

    private var inbound: SymmetricKey
    private var outbound: SymmetricKey
    private var lastReceived: UInt32?
    private var lastSent: UInt32?

    init(initialKeys: NIOSSHSessionKeys, mac: String?) throws {
        guard initialKeys.inboundEncryptionKey.bitCount == 512, initialKeys.outboundEncryptionKey.bitCount == 512 else {
            throw NIOSSHError.invalidKeySize
        }
        self.inbound = initialKeys.inboundEncryptionKey
        self.outbound = initialKeys.outboundEncryptionKey
    }

    func updateKeys(_ newKeys: NIOSSHSessionKeys) throws {
        guard newKeys.inboundEncryptionKey.bitCount == 512, newKeys.outboundEncryptionKey.bitCount == 512 else {
            throw NIOSSHError.invalidKeySize
        }
        if self.inbound != newKeys.inboundEncryptionKey { self.lastReceived = nil }
        if self.outbound != newKeys.outboundEncryptionKey { self.lastSent = nil }
        self.inbound = newKeys.inboundEncryptionKey
        self.outbound = newKeys.outboundEncryptionKey
    }

    // BoringSSL's 32-bit counter and 96-bit nonce encode the same state as OpenSSH's 64-bit
    // counter and 64-bit nonce: the counter's high word is zero for every bounded SSH packet.
    private static func withKeys<Result>(_ key: SymmetricKey, sequence: UInt32,
                                         _ body: (UnsafePointer<UInt8>, UnsafePointer<UInt8>, UnsafePointer<UInt8>) throws -> Result) rethrows -> Result {
        try key.withUnsafeBytes { bytes in
            let main = bytes.bindMemory(to: UInt8.self).baseAddress!
            let header = main.advanced(by: 32)
            return try withUnsafeBytes(of: (UInt32(0), UInt32(0), sequence.bigEndian)) {
                try body(main, header, $0.bindMemory(to: UInt8.self).baseAddress!)
            }
        }
    }

    func decryptFirstBlock(_ source: inout ByteBuffer, sequenceNumber: UInt32) throws -> UInt32 {
        guard source.readableBytes >= 4 else { throw NIOSSHError.invalidEncryptedPacketLength }
        guard self.lastReceived.map({ sequenceNumber > $0 }) ?? true else { throw CryptoKitError.authenticationFailure }

        // Leave the encrypted length in place, even if the rest arrives in another read.
        var length: UInt32 = 0
        Self.withKeys(self.inbound, sequence: sequenceNumber) { _, header, nonce in
            source.withUnsafeReadableBytes { input in
                withUnsafeMutableBytes(of: &length) { output in
                    CCryptoBoringSSL_CRYPTO_chacha_20(output.bindMemory(to: UInt8.self).baseAddress,
                        input.bindMemory(to: UInt8.self).baseAddress, 4, header, nonce, 0)
                }
            }
        }
        return UInt32(bigEndian: length)
    }

    private static func authenticate(_ ciphertext: UnsafePointer<UInt8>, count: Int, main: UnsafePointer<UInt8>,
                                     nonce: UnsafePointer<UInt8>, tag: UnsafeMutablePointer<UInt8>) {
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 32) { key in
            defer { CCryptoBoringSSL_OPENSSL_cleanse(key.baseAddress, key.count) }
            key.initialize(repeating: 0)
            CCryptoBoringSSL_CRYPTO_chacha_20(key.baseAddress, key.baseAddress, key.count, main, nonce, 0)
            withUnsafeTemporaryAllocation(of: poly1305_state.self, capacity: 1) { state in
                defer { CCryptoBoringSSL_OPENSSL_cleanse(state.baseAddress, MemoryLayout<poly1305_state>.size) }
                CCryptoBoringSSL_CRYPTO_poly1305_init(state.baseAddress, key.baseAddress)
                CCryptoBoringSSL_CRYPTO_poly1305_update(state.baseAddress, ciphertext, count)
                CCryptoBoringSSL_CRYPTO_poly1305_finish(state.baseAddress, tag)
            }
        }
    }

    func decryptAndVerifyRemainingPacket(_ source: inout ByteBuffer, sequenceNumber: UInt32) throws -> ByteBuffer {
        let length = source.readableBytes - 4 - self.macBytes
        guard length > 0, length.isMultiple(of: Self.cipherBlockSize),
              try self.decryptFirstBlock(&source, sequenceNumber: sequenceNumber) == length else {
            throw NIOSSHError.invalidEncryptedPacketLength
        }

        try Self.withKeys(self.inbound, sequence: sequenceNumber) { main, _, nonce in
            try source.withUnsafeMutableReadableBytes { bytes in
                let start = bytes.bindMemory(to: UInt8.self).baseAddress!
                try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: self.macBytes) { expected in
                    Self.authenticate(start, count: length + 4, main: main, nonce: nonce, tag: expected.baseAddress!)
                    guard CCryptoBoringSSL_CRYPTO_memcmp(expected.baseAddress, start + 4 + length, self.macBytes) == 0 else {
                        throw CryptoKitError.authenticationFailure
                    }
                }
                CCryptoBoringSSL_CRYPTO_chacha_20(start + 4, start + 4, length, main, nonce, 1)
            }
        }
        self.lastReceived = sequenceNumber
        source.moveReaderIndex(forwardBy: 4)
        guard let padding = source.readInteger(as: UInt8.self), padding >= 4 else { throw NIOSSHError.insufficientPadding }
        guard length > 1 + Int(padding), let payload = source.readSlice(length: length - 1 - Int(padding)) else {
            throw NIOSSHError.excessPadding
        }
        source.moveReaderIndex(forwardBy: Int(padding) + self.macBytes)
        return payload
    }

    func encryptPacket(_ packet: NIOSSHEncryptablePayload, to buffer: inout ByteBuffer, sequenceNumber: UInt32) throws {
        // The SSH sequence wraps, but the same key must never encrypt two packets under one nonce.
        guard self.lastSent.map({ sequenceNumber > $0 }) ?? true else {
            throw NIOSSHError.protocolViolation(protocolName: Self.cipherName, violation: "Packet sequence reused without rekey")
        }
        let offset = buffer.writerIndex
        buffer.writeRepeatingByte(0, count: 5)
        let unpadded = 1 + buffer.writeEncryptablePayload(packet)
        var padding = Self.cipherBlockSize - unpadded % Self.cipherBlockSize
        if padding < 4 { padding += Self.cipherBlockSize }
        let length = unpadded + buffer.writeSSHPaddingBytes(count: padding)
        buffer.setInteger(UInt32(length), at: offset)
        buffer.setInteger(UInt8(padding), at: offset + 4)
        buffer.writeRepeatingByte(0, count: self.macBytes)

        let index = offset - buffer.readerIndex
        Self.withKeys(self.outbound, sequence: sequenceNumber) { main, header, nonce in
            buffer.withUnsafeMutableReadableBytes { bytes in
                let start = bytes.bindMemory(to: UInt8.self).baseAddress! + index
                CCryptoBoringSSL_CRYPTO_chacha_20(start, start, 4, header, nonce, 0)
                CCryptoBoringSSL_CRYPTO_chacha_20(start + 4, start + 4, length, main, nonce, 1)
                Self.authenticate(start, count: length + 4, main: main, nonce: nonce, tag: start + 4 + length)
            }
        }
        self.lastSent = sequenceNumber
    }
}
