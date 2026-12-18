import XCTest
@testable import LibraryKit

final class MeetingTitleTests: XCTestCase {
    private func load(_ dir: URL) -> MeetingSummary { MeetingLoader.load(dir, folder: .current)! }

    func testOwnTitleWinsAndEmptyRestoresWindowTitle() throws {
        let root = Fixtures.tempDir()
        let dir = Fixtures.recording(in: root, id: Fixtures.id(1), title: "Zoom Meeting")
        XCTAssertEqual(load(dir).title, "Zoom Meeting")

        try MeetingTitle.write("  Планёрка «Ромашка»\n по витрине ", in: dir)
        XCTAssertEqual(load(dir).title, "Планёрка «Ромашка» по витрине")
        XCTAssertEqual(MeetingTitle.read(dir), "Планёрка «Ромашка» по витрине")
        // meta.json не трогаем: его пишет запись при финализации.
        let meta = try String(contentsOf: dir.appendingPathComponent("meta.json"), encoding: .utf8)
        XCTAssertTrue(meta.contains("Zoom Meeting"))

        try MeetingTitle.write("   ", in: dir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent(MeetingTitle.fileName).path))
        XCTAssertEqual(load(dir).title, "Zoom Meeting")
    }

    func testOwnTitleOverImportedAndDefaultTitle() throws {
        let root = Fixtures.tempDir()
        let dir = Fixtures.recording(in: root, id: Fixtures.id(2), meta: false)
        try #"{"schema":1,"title":"Из заметок"}"#.write(to: dir.appendingPathComponent("import.json"), atomically: true, encoding: .utf8)
        XCTAssertEqual(load(dir).title, "Из заметок")
        try MeetingTitle.write("Своё", in: dir)
        XCTAssertEqual(load(dir).title, "Своё")
    }

    func testLimitsAndBrokenFiles() throws {
        let dir = Fixtures.tempDir()
        try MeetingTitle.write(String(repeating: "я", count: 500), in: dir)
        XCTAssertEqual(MeetingTitle.read(dir)?.count, MeetingTitle.maxLength)

        let url = dir.appendingPathComponent(MeetingTitle.fileName)
        try #"{"schema":2,"title":"Будущее","updated_at":"2026-12-18T10:00:00Z"}"#.write(to: url, atomically: true, encoding: .utf8)
        XCTAssertNil(MeetingTitle.read(dir))
        try "не json".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertNil(MeetingTitle.read(dir))
        XCTAssertNil(MeetingTitle.normalize(" \n\t "))
    }

    func testWriteNeedsExistingFolder() {
        let missing = Fixtures.tempDir().appendingPathComponent("gone", isDirectory: true)
        XCTAssertThrowsError(try MeetingTitle.write("Новое", in: missing))
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
    }
}
