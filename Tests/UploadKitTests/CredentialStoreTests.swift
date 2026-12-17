import XCTest
@testable import UploadKit

final class CredentialStoreTests: XCTestCase {
    override func setUp() {
        super.setUp()
        // Только тестовый service: реальный CallRecorder.S3 не трогаем.
        CredentialStore.keychainService = "CallRecorder.S3.tests." + UUID().uuidString
        CredentialStore.delete()
    }

    override func tearDown() {
        CredentialStore.delete()
        CredentialStore.keychainService = "CallRecorder.S3"
        super.tearDown()
    }

    func testSaveLoadDeleteRoundtrip() throws {
        XCTAssertNil(CredentialStore.load())
        let creds = S3Credentials(accessKeyId: "TESTKEY123", secretAccessKey: "test-secret-456")
        try CredentialStore.save(creds)
        XCTAssertEqual(CredentialStore.load(), creds)

        let updated = S3Credentials(accessKeyId: "OTHERKEY", secretAccessKey: "other-secret")
        try CredentialStore.save(updated)
        XCTAssertEqual(CredentialStore.load(), updated)

        CredentialStore.delete()
        XCTAssertNil(CredentialStore.load())
    }
}
