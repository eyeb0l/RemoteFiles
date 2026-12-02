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

import NIOCore

struct SSHPacketParser {
    enum State {
        case initialized
        case cleartextWaitingForLength
        case cleartextWaitingForBytes(UInt32)
        case encryptedWaitingForLength(NIOSSHTransportProtection)
        case encryptedWaitingForBytes(UInt32, NIOSSHTransportProtection)
    }

    private var buffer: ByteBuffer
    private var state: State
    private var sequenceNumber: UInt32 = 0
    private var firstPacketWasKeyExchange: Bool?
    var strictKeyExchange = false
    var discardNextKeyExchangeGuess = false
    private let maximumPacketSize: Int
    internal static let defaultMaximumPacketSize = 1 << 17

    /// Testing only: the number of bytes we can discard from this buffer.
    internal var _discardableBytes: Int {
        self.buffer.readerIndex
    }

    init(allocator: ByteBufferAllocator, maximumPacketSize: Int = defaultMaximumPacketSize) {
        // Assert that users don't provide a packet size lower than allowed by spec
        precondition(maximumPacketSize >= 32768, "Maximum Packet Size is below minimum requirement as specified by RFC 4254")
        precondition(maximumPacketSize <= (1 << 24), "Maximum Packet Size is set abnormally high")

        self.buffer = allocator.buffer(capacity: 0)
        self.state = .initialized
        self.maximumPacketSize = maximumPacketSize
    }

    /// RemoteFiles: what parsing leaves behind is at most one incomplete packet, which
    /// `maximumPacketSize` bounds. More than that is data nothing is consuming, such as a packet
    /// that failed to decrypt and is retried on every read, so it is refused rather than kept.
    internal static let unparsedSlack = 1024

    mutating func append(bytes: inout ByteBuffer) throws {
        guard self.buffer.readableBytes <= self.maximumPacketSize + Self.unparsedSlack else {
            throw NIOSSHError.protocolViolation(protocolName: "transport", violation: "Received data is not being consumed")
        }
        self.buffer.writeBuffer(&bytes)
    }

    /// Encryption schemes can be added to a packet parser whenever encryption is negotiated.
    /// They must be added monotonically, and may only be added once, while the parser is in an
    /// idle state.
    mutating func addEncryption(_ protection: NIOSSHTransportProtection) {
        switch self.state {
        case .cleartextWaitingForLength:
            self.state = .encryptedWaitingForLength(protection)
        case .encryptedWaitingForLength:
            self.state = .encryptedWaitingForLength(protection)
        case .cleartextWaitingForBytes, .initialized, .encryptedWaitingForBytes:
            preconditionFailure("Adding encryption in invalid state: \(self.state)")
        }
        if self.strictKeyExchange {
            self.sequenceNumber = 0
        }
    }

    func validateStrictKeyExchangeStart() throws {
        guard self.firstPacketWasKeyExchange == true, self.sequenceNumber == 1 else {
            throw NIOSSHError.protocolViolation(protocolName: "strict key exchange", violation: "KEXINIT was not the first binary packet")
        }
    }

    mutating func nextPacket() throws -> SSHMessage? {
        while let message = try self.readPacket() {
            if case .discardedKeyExchangeGuess = message {
                self.discardNextKeyExchangeGuess = false
                continue
            }
            return message
        }
        return nil
    }

    private mutating func readPacket() throws -> SSHMessage? {
        // This parser has a slightly strange strategy: we leave the packet length field in the buffer until we're done.
        // This is necessary because some transport protection schemes need the length field for MACing purposes, and can
        // benefit from us maintaining the state instead of having to do it themselves.
        defer {
            self.reclaimBytes()
        }

        switch self.state {
        case .initialized:
            if let version = try self.readVersion() {
                self.state = .cleartextWaitingForLength
                return .version(version)
            }
            return nil
        case .cleartextWaitingForLength:
            if let length = self.buffer.getInteger(at: self.buffer.readerIndex, as: UInt32.self) {
                if length >= self.maximumPacketSize {
                    throw NIOSSHError.invalidEncryptedPacketLength
                }

                if let message = try self.parsePlaintext(length: length) {
                    self.state = .cleartextWaitingForLength
                    return message
                }
                self.state = .cleartextWaitingForBytes(length)
                return nil
            }
            return nil
        case .cleartextWaitingForBytes(let length):
            if let message = try self.parsePlaintext(length: length) {
                self.state = .cleartextWaitingForLength
                return message
            }
            return nil
        case .encryptedWaitingForLength(let protection):
            guard let length = try self.decryptLength(protection: protection) else {
                return nil
            }

            if let message = try self.parseCiphertext(length: length, protection: protection) {
                self.state = .encryptedWaitingForLength(protection)
                self.sequenceNumber = self.sequenceNumber &+ 1
                return message
            }
            self.state = .encryptedWaitingForBytes(length, protection)
            return nil
        case .encryptedWaitingForBytes(let length, let protection):
            if let message = try self.parseCiphertext(length: length, protection: protection) {
                self.state = .encryptedWaitingForLength(protection)
                self.sequenceNumber = self.sequenceNumber &+ 1
                return message
            }
            return nil
        }
    }

    private mutating func reclaimBytes() {
        if self.buffer.readerIndex > 1024, self.buffer.readerIndex > (self.buffer.readableBytes / 2) {
            self.buffer.discardReadBytes()
        }
    }

    internal static let maximumAllowedVersionSize = 4096
    private mutating func readVersion() throws -> String? {
        // Looking for a complete SSH version string, potentially with pre-lines
        let slice = self.buffer.readableBytesView

        // Prevent the consumed bytes for a version from exceeding the defined maximum allowed size
        // In practice, if SSH version packets come anywhere near this it's already likely an attack
        // More data cannot be blindly regarded as malicious though, since this might contain multiple packets
        let maxIndex = slice.index(slice.startIndex, offsetBy: min(slice.count, Self.maximumAllowedVersionSize))

        var lastLineEndIndex: ByteBufferView.Index?

        for index in slice.startIndex ..< slice.endIndex {
            if index > maxIndex {
                // Does not account for `CRLF`
                throw NIOSSHError.excessiveVersionLength
            }

            if slice[index] == 10 { // Found a line ending
                let lineStartIndex = lastLineEndIndex?.advanced(by: 1) ?? slice.startIndex
                let lineSlice = slice[lineStartIndex..<index]

                // Check if this line looks like an SSH version (any SSH version, not just 2.0)
                if lineSlice.count >= 4 && lineSlice.starts(with: "SSH-".utf8) {
                    // RemoteFiles: return the identification string alone. A server may send other lines
                    // first (RFC 4253, section 4.2), and this string goes into the key-exchange hash, so
                    // returning those lines with it made the host's signature fail to verify.
                    var version = String(decoding: lineSlice, as: UTF8.self)
                    // read including \n
                    self.buffer.moveReaderIndex(forwardBy: slice.startIndex.distance(to: index).advanced(by: 1))
                    // Remove the trailing \r if present (but keep \n removal logic for consistency)
                    if version.last == "\r" {
                        version.removeLast()
                    }
                    return version
                }

                lastLineEndIndex = index
            }
        }

        return nil
    }

    private mutating func decryptLength(protection: NIOSSHTransportProtection) throws -> UInt32? {
        let blockSize = protection.cipherBlockSize
        guard self.buffer.readableBytes >= blockSize else {
            return nil
        }

        try protection.decryptFirstBlock(&self.buffer)

        // This force unwrap is safe because we must have a block size, and a block size is always going to be more than 4 bytes.
        let packetLength = self.buffer.getInteger(at: self.buffer.readerIndex, as: UInt32.self)!
        return try Self.validatedEncryptedPacketLength(
            packetLength: packetLength,
            macBytes: protection.macBytes,
            maximumPacketSize: self.maximumPacketSize
        )
    }

    /// Validates the untrusted packet length before it is used to size a read.
    ///
    /// Kept separate from decryption so the integer boundary can be regression tested without
    /// requiring a live transport protection instance.
    internal static func validatedEncryptedPacketLength(
        packetLength: UInt32,
        macBytes: Int,
        maximumPacketSize: Int
    ) throws -> UInt32 {
        guard let macBytes = UInt32(exactly: macBytes) else {
            throw NIOSSHError.invalidEncryptedPacketLength
        }

        let (decryptedLength, overflow) = packetLength.addingReportingOverflow(macBytes)
        guard !overflow,
              let decryptedLengthAsInt = Int(exactly: decryptedLength),
              decryptedLengthAsInt < maximumPacketSize
        else {
            throw NIOSSHError.invalidEncryptedPacketLength
        }

        return decryptedLength
    }

    private mutating func parsePlaintext(length: UInt32) throws -> SSHMessage? {
        let message: SSHMessage? = try self.buffer.rewindReaderOnError { buffer in
            guard var buffer = buffer.readSlice(length: Int(length) + MemoryLayout<UInt32>.size) else {
                return nil
            }

            // We have enough length. Skip over the frame length now.
            buffer.moveReaderIndex(forwardBy: MemoryLayout<UInt32>.size)

            let content = try buffer.sliceContentFromPadding()
            guard buffer.readableBytes == 0 else { throw NIOSSHError.invalidPacketFormat }
            return try Self.decode(content, sequenceNumber: sequenceNumber, discardGuess: discardNextKeyExchangeGuess)
        }
        guard let message else { return nil }
        if self.strictKeyExchange {
            try message.validateStrictInitialKeyExchange(sequenceNumber: self.sequenceNumber)
        }
        if self.firstPacketWasKeyExchange == nil {
            if case .keyExchange = message {
                self.firstPacketWasKeyExchange = true
            } else {
                self.firstPacketWasKeyExchange = false
            }
        }
        self.sequenceNumber = self.sequenceNumber &+ 1
        return message
    }

    private mutating func parseCiphertext(length: UInt32, protection: NIOSSHTransportProtection) throws -> SSHMessage? {
        try self.buffer.rewindReaderOnError { buffer in
            guard var buffer = buffer.readSlice(length: Int(length) + MemoryLayout<UInt32>.size) else {
                return nil
            }

            let content = try protection.decryptAndVerifyRemainingPacket(&buffer, sequenceNumber: sequenceNumber)
            guard buffer.readableBytes == 0 else { throw NIOSSHError.invalidPacketFormat }
            return try Self.decode(content, sequenceNumber: sequenceNumber, discardGuess: discardNextKeyExchangeGuess)
        }
    }

    private static func decode(_ payload: ByteBuffer, sequenceNumber: UInt32, discardGuess: Bool) throws -> SSHMessage {
        var payload = payload
        if discardGuess {
            // RFC 4253 reserves 30 through 49 for method-specific packets. The guessed
            // method's wire format can differ from the method we agreed to use.
            guard let type = payload.getInteger(at: payload.readerIndex, as: UInt8.self),
                  (30...49).contains(type) else {
                throw NIOSSHError.protocolViolation(protocolName: "key exchange", violation: "Expected a guessed method packet")
            }
            return .discardedKeyExchangeGuess
        }

        do {
            guard let message = try payload.readSSHMessage(), payload.readableBytes == 0 else {
                throw NIOSSHError.invalidPacketFormat
            }
            return message
        } catch SSHMessage.ParsingError.unknownType {
            return .unrecognizedPacket(sequenceNumber: sequenceNumber)
        }
    }
}

private extension ByteBuffer {
    /// Given a ByteBuffer that is exactly the size of a packet with padding (i.e. the padding byte is first),
    /// slices out the part of the packet that is content and returns it, while moving the reader index over the entire
    /// packet.
    mutating func sliceContentFromPadding() throws -> ByteBuffer {
        guard let paddingLength = self.readInteger(as: UInt8.self) else {
            throw NIOSSHError.insufficientPadding
        }

        guard let contentSlice = self.readSlice(length: self.readableBytes - Int(paddingLength)) else {
            throw NIOSSHError.excessPadding
        }

        guard self.readerIndex + Int(paddingLength) == self.writerIndex else {
            throw NIOSSHError.invalidPacketFormat
        }

        self.moveReaderIndex(forwardBy: Int(paddingLength))

        return contentSlice
    }
}
