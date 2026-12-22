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
        var length = 0
        let encoded = data(count: capacity) { length = fill($0) }
        let symbols = encoded.prefix(length)
        // Foundation frees what it had decoded, unwiped, when it meets a bad character. BoringSSL decodes
        // into memory of ours, but is stricter about padding. So it takes all but the last whole group
        // before any padding, and Foundation the few characters left, which keeps Foundation's answer.
        let body = symbols.prefix(max(0, (symbols.firstIndex(of: UInt8(ascii: "=")) ?? symbols.endIndex) - symbols.startIndex - 4) / 4 * 4)
        guard let tail = Data(base64Encoded: symbols.dropFirst(body.count)) else { return nil }
        var decodes = true
        let decoded = data(count: body.count / 4 * 3 + tail.count) { bytes in
            tail.copyBytes(to: UnsafeMutableRawBufferPointer(rebasing: bytes[(body.count / 4 * 3)...]))
            guard !body.isEmpty else { return }
            var written = 0
            decodes = body.withUnsafeBytes {
                CCryptoBoringSSL_EVP_DecodeBase64(bytes.bindMemory(to: UInt8.self).baseAddress, &written, body.count / 4 * 3,
                                                  $0.bindMemory(to: UInt8.self).baseAddress, body.count)
            } == 1
        }
        return decodes ? decoded : nil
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
