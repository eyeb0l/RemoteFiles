//===----------------------------------------------------------------------===//
//
// This source file is part of the SwiftNIO open source project
//
// Copyright (c) 2019 Apple Inc. and the SwiftNIO project authors
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of SwiftNIO project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

import CCryptoBoringSSL
import Crypto
import Foundation
import NIOCore

/// The result of a round of key exchange.
///
/// A round of key exchange generates a number of keys and also generates an exchange hash.
/// This exchange hash is used for a number of purposes.
public struct KeyExchangeResult {
    /// The session ID to use for this connection. Will be static across the lifetime of a connection.
    public var sessionID: ByteBuffer

    public var keys: NIOSSHSessionKeys

    public init(sessionID: ByteBuffer, keys: NIOSSHSessionKeys) {
        self.sessionID = sessionID
        self.keys = keys
    }
}

extension KeyExchangeResult: Equatable {}

/// The session keys generated as a result of a round of key exchange.
///
/// SSH key exchange generates one shared secret, which is then used to generate
/// 6 pieces of data:
///
/// 1. Initial IV, client to server
/// 2. Initial IV, server to client
/// 3. Encryption key, client to server
/// 4. Encryption key, server to client
/// 5. MAC key, client to server
/// 6. MAC key, server to client.
///
/// This object represents these 6 pieces of data using appropriate data types to record
/// them.
///
/// Of these types, the encryption keys and the MAC keys are intended to be secret, and so
/// we store them in the `SymmetricKey` types. The IVs do not need to be secret, and so are
/// stored in regular heap buffers.
public struct NIOSSHSessionKeys {
    public var initialInboundIV: [UInt8]

    public var initialOutboundIV: [UInt8]

    public var inboundEncryptionKey: SymmetricKey

    public var outboundEncryptionKey: SymmetricKey

    public var inboundMACKey: SymmetricKey

    public var outboundMACKey: SymmetricKey

    public init(initialInboundIV: [UInt8], initialOutboundIV: [UInt8], inboundEncryptionKey: SymmetricKey, outboundEncryptionKey: SymmetricKey, inboundMACKey: SymmetricKey, outboundMACKey: SymmetricKey) {
        self.initialInboundIV = initialInboundIV
        self.initialOutboundIV = initialOutboundIV
        self.inboundEncryptionKey = inboundEncryptionKey
        self.outboundEncryptionKey = outboundEncryptionKey
        self.inboundMACKey = inboundMACKey
        self.outboundMACKey = outboundMACKey
    }
}

extension NIOSSHSessionKeys: Equatable {}

/// A helper structure that stores the expected key sizes for a key negotiation.
///
/// The key exchange result is transformed into keys by the application of a number of
/// hash function invocations. The output of these hash functions is truncated to an appropriate
/// length as needed, which means we need to ensure the code doing the calculation knows how
/// to truncate appropriately.
public struct ExpectedKeySizes {
    public var ivSize: Int

    public var encryptionKeySize: Int

    public var macKeySize: Int

    public init(ivSize: Int, encryptionKeySize: Int, macKeySize: Int) {
        self.ivSize = ivSize
        self.encryptionKeySize = encryptionKeySize
        self.macKeySize = macKeySize
    }
}

extension NIOSSHSessionKeys {
    /// RFC 4253 §7.2. The caller has hashed its exchange-specific encoding of K followed by H.
    /// ChaCha20 needs 64 bytes per direction, more than one SHA-256 or SHA-384 digest.
    static func derive<H: HashFunction>(base: H, sessionID: ByteBuffer, role: SSHConnectionRole,
                                        sizes: ExpectedKeySizes) -> NIOSSHSessionKeys {
        func derive(_ letter: UInt8, count: Int) -> SymmetricKey {
            guard count > 0 else { return SymmetricKey(data: [UInt8]()) }
            return withUnsafeTemporaryAllocation(byteCount: count, alignment: 1) { bytes in
                defer { CCryptoBoringSSL_OPENSSL_cleanse(bytes.baseAddress, count) }
                var written = 0
                while written < count {
                    var hasher = base
                    if written == 0 {
                        hasher.update(data: [letter])
                        hasher.update(data: sessionID.readableBytesView)
                    } else {
                        // Each extension hashes all key bytes so far, without the letter or session ID.
                        hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: bytes.prefix(written)))
                    }
                    hasher.finalize().withUnsafeBytes { digest in
                        let size = min(digest.count, count - written)
                        bytes.baseAddress!.advanced(by: written).copyMemory(from: digest.baseAddress!, byteCount: size)
                        written += size
                    }
                }
                return SymmetricKey(data: UnsafeRawBufferPointer(bytes))
            }
        }

        func iv(_ letter: UInt8) -> [UInt8] {
            derive(letter, count: sizes.ivSize).withUnsafeBytes { Array($0) }
        }
        let client = (iv: iv(UInt8(ascii: "A")), encryption: derive(UInt8(ascii: "C"), count: sizes.encryptionKeySize),
                      mac: derive(UInt8(ascii: "E"), count: sizes.macKeySize))
        let server = (iv: iv(UInt8(ascii: "B")), encryption: derive(UInt8(ascii: "D"), count: sizes.encryptionKeySize),
                      mac: derive(UInt8(ascii: "F"), count: sizes.macKeySize))
        let (inbound, outbound) = role.isClient ? (server, client) : (client, server)
        return NIOSSHSessionKeys(initialInboundIV: inbound.iv, initialOutboundIV: outbound.iv,
                                 inboundEncryptionKey: inbound.encryption, outboundEncryptionKey: outbound.encryption,
                                 inboundMACKey: inbound.mac, outboundMACKey: outbound.mac)
    }
}
