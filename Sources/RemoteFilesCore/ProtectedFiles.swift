import Crypto
import Foundation

// iOS encrypts the app's files by class. The filesystem the tests use on macOS has no classes and refuses
// a write that names one, so there these do nothing.

extension Data.WritingOptions {
    #if os(iOS)
    /// Closed whenever the device is locked.
    static let protected = completeFileProtection
    /// May be created while the device is locked, and is as closed as `protected` once written.
    static let protectedUnlessOpen = completeFileProtectionUnlessOpen
    #else
    static let protected: Self = [], protectedUnlessOpen: Self = []
    #endif
}

extension FileManager {
    func protect(_ url: URL, as protection: FileProtectionType = .complete) throws {
        #if os(iOS)
        try setAttributes([.protectionKey: protection], ofItemAtPath: url.path)
        #endif
    }

    /// Makes a queue's folder. A download, or the staged file of an upload, may stay open while the device
    /// is locked; a completed download is then given complete protection.
    func createTransferDirectory(at url: URL) throws {
        try createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try url.excludeFromBackup()
        try protect(url, as: .completeUnlessOpen)
    }
}

extension URL {
    /// An atomic write makes a new file each time, so a file written that way needs this again after each write.
    func excludeFromBackup() throws {
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        var url = self
        try url.setResourceValues(values)
    }
}

extension FileHandle {
    /// `read(upToCount:)` for a loop. Foundation leaves every block it reads in the thread's autorelease pool,
    /// which isn't emptied until long after the loop, so without this one reading a file in pieces holds all of it.
    func readChunk(upToCount count: Int) throws -> Data? {
        try autoreleasepool { try read(upToCount: count) }
    }
}

extension SHA256.Digest {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
