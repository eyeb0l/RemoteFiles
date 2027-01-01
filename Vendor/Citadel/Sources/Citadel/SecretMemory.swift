import CCryptoBoringSSL
import Foundation
import NIO

/// RemoteFiles: memory for decrypted key material, zeroed before it is freed.
///
/// Swift frees `Data`, arrays and `ByteBuffer`s with their contents in place. Anything here that holds a
/// passphrase, a derived key or a private key lives in one of these allocations instead, or in a
/// `ByteBuffer` whose storage is wiped where it goes out of use. A `String` can't be wiped, so key text
/// is read in place and never copied into another one.
public enum SecretMemory {
    /// `count` bytes for `fill` to write, zeroed when the last reference to the `Data` or a slice of it
    /// goes, on whatever path that happens. Changing the `Data` while it is shared copies it, as for any
    /// other, and that copy is an ordinary one. Use `startIndex`: a short one does not start at zero.
    public static func data(count: Int, _ fill: (UnsafeMutableRawBufferPointer) throws -> Void) rethrows -> Data {
        guard count > 0 else { return Data() }
        // Foundation stores 14 bytes or fewer inside the Data value itself, where nothing can wipe them,
        // and a passphrase may be that short. It keeps a slice that starts above zero in its allocation.
        let offset = count < 32 ? 32 : 0
        let allocation = UnsafeMutableRawBufferPointer.allocate(byteCount: offset + count, alignment: 16)
        allocation.initializeMemory(as: UInt8.self, repeating: 0)
        let data = Data(bytesNoCopy: allocation.baseAddress!, count: allocation.count, deallocator: .custom { _, _ in
            wipe(allocation)
            allocation.deallocate()
        })
        try withExtendedLifetime(data) { try fill(UnsafeMutableRawBufferPointer(rebasing: allocation[offset...])) }
        return offset == 0 ? data : data[offset...]
    }

    public static func data(copying bytes: some Collection<UInt8>) -> Data {
        data(count: bytes.count) { $0.copyBytes(from: bytes) }
    }

    /// Takes over what a framework returned in an ordinary `Data`, which is left empty and wiped. Only the
    /// caller may hold `source`: if its bytes are shared, the other reference keeps them.
    ///
    /// Never for a CryptoKit key's `rawRepresentation`. That `Data` points into the key's own memory, so
    /// this would destroy the key, and CryptoKit wipes that memory itself.
    public static func data(moving source: inout Data) -> Data {
        defer {
            source.withUnsafeMutableBytes { wipe($0) }
            source = Data()
        }
        return data(copying: source)
    }

    /// Decodes base64 as `Data(base64Encoded:)` does, ignoring white space, without copying `text`.
    public static func data(base64Encoded text: some StringProtocol) -> Data? {
        decoded(capacity: text.utf8.count) { bytes in
            var length = 0
            for character in text where !character.isWhitespace {
                for byte in character.utf8 { bytes[length] = byte; length += 1 }
            }
            return length
        }
    }

    /// The same for text held as bytes, of which only ASCII white space is ignored.
    public static func data(base64Encoded text: Data) -> Data? {
        decoded(capacity: text.count) { bytes in
            var length = 0
            for byte in text where !isWhitespace(byte) { bytes[length] = byte; length += 1 }
            return length
        }
    }

    public static func isWhitespace(_ byte: UInt8) -> Bool { byte == 0x20 || (0x09...0x0D).contains(byte) }

    /// `fill` writes base64 without white space, and returns its length.
    private static func decoded(capacity: Int, _ fill: (UnsafeMutableRawBufferPointer) -> Int) -> Data? {
        var length = 0, required = 0
        var splitPadding = false
        let encoded = data(count: capacity) { bytes in
            length = fill(bytes)
            // Foundation ignores surplus trailing padding, but requires the last quartet to be complete.
            var end = length
            while end > 0, bytes[end - 1] == UInt8(ascii: "=") { end -= 1 }
            required = (end + 3) / 4 * 4
            // Foundation also accepts a final "ab=c", yielding the first byte and the value of c.
            // Decode "abAc" in place of it and discard the middle output byte below.
            if end >= 4, end == required, bytes[end - 2] == UInt8(ascii: "=") {
                bytes[end - 2] = UInt8(ascii: "A")
                splitPadding = true
            }
        }
        if length == 0 { return Data() }
        guard length >= 4, required <= length else { return nil }
        if required == 0 { return data(count: 1) { _ in } } // Foundation decodes "====" as one zero.

        // Decode every quartet directly into the same wiped allocation, even when the final group
        // contains only one private byte. A failed decode can leave a partial result here too.
        var written = 0, success = false
        let decoded = data(count: required / 4 * 3) { bytes in
            success = encoded.withUnsafeBytes {
                CCryptoBoringSSL_EVP_DecodeBase64(bytes.bindMemory(to: UInt8.self).baseAddress, &written, bytes.count,
                                                  $0.bindMemory(to: UInt8.self).baseAddress, required)
            } == 1
            if success, splitPadding {
                bytes[written - 2] = bytes[written - 1]
                bytes[written - 1] = 0
                written -= 1
            }
        }
        return success ? decoded.prefix(written) : nil
    }

    /// `text` without white space at either end, sharing its storage. `trimmingCharacters(in:)` copies.
    public static func trimmed(_ text: String) -> Substring {
        let blank = CharacterSet.whitespacesAndNewlines, scalars = text.unicodeScalars
        guard let first = scalars.firstIndex(where: { !blank.contains($0) }),
              let last = scalars.lastIndex(where: { !blank.contains($0) }) else { return "" }
        return Substring(scalars[first...last])
    }

    static func wipe(_ bytes: UnsafeMutableRawBufferPointer) {
        guard let start = bytes.baseAddress, bytes.count > 0 else { return }
        #if DEBUG
        let observer = observer
        let before = observer == nil ? [] : Array(bytes)
        #endif
        CCryptoBoringSSL_OPENSSL_cleanse(start, bytes.count)
        #if DEBUG
        observer?(before, Array(bytes))
        #endif
    }

    #if DEBUG
    static let isObservable = true
    private static let observerLock = NSLock()
    nonisolated(unsafe) private static var currentObserver: (@Sendable (_ before: [UInt8], _ after: [UInt8]) -> Void)?
    /// For tests: called at each wipe with the bytes as they were and as they are, while the memory is
    /// still allocated. A release build has no such hook, only a stand-in so that the tests compile and skip.
    static var observer: (@Sendable (_ before: [UInt8], _ after: [UInt8]) -> Void)? {
        get { observerLock.withLock { currentObserver } }
        set { observerLock.withLock { currentObserver = newValue } }
    }
    #else
    static let isObservable = false
    static var observer: (@Sendable (_ before: [UInt8], _ after: [UInt8]) -> Void)? { get { nil } set {} }
    #endif
}

extension ByteBuffer {
    /// RemoteFiles: zeroes this buffer's storage in place, and so every slice that shares it. For the end
    /// of a scope that decoded a secret into the buffer. The mutating accessors would copy shared storage
    /// and wipe the copy.
    func wipeStorage() {
        withVeryUnsafeBytes { SecretMemory.wipe(UnsafeMutableRawBufferPointer(mutating: $0)) }
    }
}
