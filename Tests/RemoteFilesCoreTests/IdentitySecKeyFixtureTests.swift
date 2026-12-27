import XCTest
import NIOSSH
@testable import RemoteFilesCore

final class IdentitySecKeyFixtureTests: XCTestCase {
    func testSecKeyRSAAndECDSAUIFixturesImportRepeatedly() throws {
        for iteration in 0..<32 {
            for fixture in try ImportedIdentityUIFixture.make() {
                let imported = try OpenSSHIdentityParser.parse(fixture.privateText, passphrase: nil)
                XCTAssertEqual(String(openSSHPublicKey: imported.key.nioPrivateKey.publicKey),
                               fixture.publicKey, "Fixture \(fixture.name), iteration \(iteration)")
            }
        }
    }
}
