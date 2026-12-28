import XCTest

extension XCTestCase {
    /// A path of its own for a file or folder the test makes. Whatever is there when the test ends is deleted,
    /// after any teardown block the test adds later.
    func temporaryURL(extension pathExtension: String = "") -> URL {
        var url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        if !pathExtension.isEmpty { url.appendPathExtension(pathExtension) }
        addTeardownBlock { [url] in try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// The same, for an empty folder that is already there.
    func temporaryFolder() throws -> URL {
        let url = temporaryURL()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
