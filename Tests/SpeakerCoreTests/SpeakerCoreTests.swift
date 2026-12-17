import XCTest
@testable import SpeakerCore

final class SpeakerCoreTests: XCTestCase {
    private func directory() throws -> URL {
        let root = try XCTUnwrap(ProcessInfo.processInfo.environment["CALLRECORDER_HOME"])
        let url = URL(fileURLWithPath: root).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    func testJournalHeartbeatNullAndCrashRecovery() throws {
        let dir = try directory()
        var journal = try SpeakerJournal(directory: dir, app: "us.zoom.xos")
        XCTAssertTrue(try journal.append(.init(t: 0, name: nil, conf: 0, reason: "no-border")))
        XCTAssertTrue(try journal.append(.init(t: 2, name: "Анна", conf: 0.8, reason: "border-and-label")))
        XCTAssertFalse(try journal.append(.init(t: 10, name: "Анна", conf: 0.9, reason: "border-and-label")))
        XCTAssertTrue(try journal.append(.init(t: 12, name: "Анна", conf: 0.9, reason: "border-and-label")))
        XCTAssertTrue(try journal.append(.init(t: 14, name: nil, conf: 0, reason: "window-unavailable")))
        XCTAssertThrowsError(try SpeakerFiles.finalize(in: dir), "живой writer удерживает lock")
        try journal.close()
        let handle = try FileHandle(forWritingTo: dir.appendingPathComponent(SpeakerFiles.journal))
        try handle.seekToEnd(); try handle.write(contentsOf: Data("{\"t\":16,\"name\":".utf8)); try handle.close()
        XCTAssertTrue(try SpeakerFiles.finalize(in: dir))
        let data = try Data(contentsOf: dir.appendingPathComponent(SpeakerFiles.final))
        let document = try JSONDecoder().decode(SpeakerDocument.self, from: data)
        XCTAssertEqual(document.schema, 1); XCTAssertEqual(document.app, "us.zoom.xos")
        XCTAssertEqual(document.samples.map(\.t), [0,2,12,14]); XCTAssertNil(document.samples.last?.name)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("\"name\":null"))
        XCTAssertTrue(try SpeakerFiles.finalize(in: dir), "повтор безопасен")
    }
    func testMissingJournalAndDurationClipping() throws {
        let dir = try directory(); XCTAssertFalse(try SpeakerFiles.finalize(in: dir))
        var journal = try SpeakerJournal(directory: dir, app: "a")
        try journal.append(.init(t: 1, name: "A", conf: 1, reason: "border"))
        try journal.append(.init(t: 5, name: "B", conf: 1, reason: "border")); try journal.close()
        try SpeakerFiles.finalize(in: dir, duration: 3)
        let result = try JSONDecoder().decode(SpeakerDocument.self, from: Data(contentsOf: dir.appendingPathComponent(SpeakerFiles.final)))
        XCTAssertEqual(result.samples.map(\.name), ["A"])
    }
    func testClockUsesCaptureStartAndMonotonicElapsed() {
        let clock = SpeakerClock(startedAt: Date(timeIntervalSince1970: 100), now: Date(timeIntervalSince1970: 103), uptime: 500)
        XCTAssertEqual(clock.time(uptime: 500), 3); XCTAssertEqual(clock.time(uptime: 510), 13)
    }
    func testSelfMarkersAndConferenceWindowSelection() {
        for value in ["Анна (Я)", "Alex (You)", "Анна (Вы)", "Вы"] { XCTAssertTrue(SpeakerIdentity.inspect(value).isSelf) }
        XCTAssertFalse(SpeakerIdentity.inspect("Выборов").isSelf)
        XCTAssertEqual(SpeakerIdentity.inspect("Alex (You)").normalized, "alex")
        let chat = SpeakerWindow(id: 1, title: "Zoom Workplace", area: 1_000_000)
        let call = SpeakerWindow(id: 2, title: "Zoom Meeting", area: 400_000)
        XCTAssertEqual(SpeakerWindow.choose([chat, call], app: "zoom"), call)
        XCTAssertNil(SpeakerWindow.choose([chat], app: "zoom"))
        XCTAssertNil(SpeakerWindow.choose([.init(id: 1, title: "Телемост", area: 800_000)], app: "telemost"))
    }
    func testInvalidSampleDoesNotEnterJournal() throws {
        var journal = try SpeakerJournal(directory: directory(), app: "a")
        XCTAssertThrowsError(try journal.append(.init(t: -.infinity, name: "A", conf: 1, reason: "x")))
        XCTAssertThrowsError(try journal.append(.init(t: 0, name: "A", conf: 2, reason: "x")))
        try journal.close()
    }
}
