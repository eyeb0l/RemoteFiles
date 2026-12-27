import Foundation
@testable import RemoteFilesCore

/// A stand-in server whose calls fail unless a test implements them, so a fake says only what its test
/// uses. An implementation whose signature no longer matches `RemoteFileService` compiles and is ignored.
protocol FakeFileService: RemoteFileService {}

extension FakeFileService {
    func listDirectory(profile: ConnectionProfile, path: String) async throws -> DirectorySnapshot { throw RemoteFileError.unsupportedFile }
    func readFile(profile: ConnectionProfile, path: String, limit: Int) async throws -> Data { throw RemoteFileError.unsupportedFile }
    func resolveEntry(profile: ConnectionProfile, path: String) async throws -> RemoteEntry { throw RemoteFileError.unsupportedFile }
    func disconnect() async {}
}
