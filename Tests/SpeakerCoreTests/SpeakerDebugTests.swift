import Foundation
import SpeakerDebugStorage
import SpeakerCore
import XCTest

final class SpeakerDebugTests: XCTestCase {
    private func root() throws -> URL {
        let home = try XCTUnwrap(ProcessInfo.processInfo.environment["CALLRECORDER_HOME"])
        let root = URL(fileURLWithPath: home).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    private func sample(_ t: Double, _ name: String? = "Анна", _ reason: String = "border") -> SpeakerSample {
        .init(t: t, name: name, conf: name == nil ? 0 : 0.9, reason: reason)
    }
    func testDebugPathIsOutsideRecordingsAndRoundTripsConfiguration() throws {
        let home = try root(), recording = home.appendingPathComponent("recordings/call-123")
        let config = SpeakerTrackerConfiguration(debugRoot: SpeakerDebugFiles.root(dataRoot: home), ownNames: "Анна, Ann")
        XCTAssertEqual(try JSONDecoder().decode(SpeakerTrackerConfiguration.self, from: JSONEncoder().encode(config)), config)
        let store = try SpeakerDebugStore(root: XCTUnwrap(config.debugRoot), recordingID: recording.lastPathComponent)
        XCTAssertEqual(store.directory.path, home.appendingPathComponent("speaker-debug/call-123").path)
        XCTAssertFalse(store.directory.path.hasPrefix(recording.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: recording.path))
        XCTAssertThrowsError(try SpeakerDebugStore(root: home, recordingID: "../recordings"))
    }
    func testThirtySecondHeartbeatAndReasonNameChangesAreThrottled() throws {
        let store = try SpeakerDebugStore(root: root(), recordingID: "call")
        var encodes = 0
        func append(_ s: SpeakerSample) throws -> Bool {
            try store.append(s, metadata: [:]) { encodes += 1; return Data([1, 2, 3]) }
        }
        XCTAssertTrue(try append(sample(0)))
        XCTAssertFalse(try append(sample(1, "Борис")))
        XCTAssertTrue(try append(sample(2, "Борис")))
        XCTAssertFalse(try append(sample(31, "Борис")))
        XCTAssertTrue(try append(sample(32, "Борис")))
        XCTAssertTrue(try append(sample(34, nil, "no-border")))
        XCTAssertFalse(try append(sample(35, nil, "ocr-backoff")))
        XCTAssertTrue(try append(sample(36, nil, "ocr-backoff")))
        XCTAssertEqual(encodes, 5)
        let files = try FileManager.default.contentsOfDirectory(at: store.directory, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.filter { $0.pathExtension == "jpg" }.count, 5)
        XCTAssertEqual(files.filter { $0.pathExtension == "json" }.count, 5)
    }
    func testFrameFilenamesAreZeroPaddedAndHaveNoWhitespace() throws {
        let store = try SpeakerDebugStore(root: root(), recordingID: "call")
        try store.append(sample(4.910), metadata: [:]) { Data([1]) }
        let files = try FileManager.default.contentsOfDirectory(at: store.directory, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 2)
        for file in files {
            XCTAssertTrue(file.lastPathComponent.hasPrefix("t000004.910-"), file.lastPathComponent)
            XCTAssertFalse(file.lastPathComponent.contains(where: \.isWhitespace))
        }
        let jsonURL = try XCTUnwrap(files.first { $0.pathExtension == "json" })
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: jsonURL)) as? [String: Any])
        XCTAssertEqual(json["image"] as? String, files.first { $0.pathExtension == "jpg" }?.lastPathComponent)
    }
    func testSizeLimitStopsImagesButKeepsJSONAndSurvivesReopening() throws {
        let root = try root(), store = try SpeakerDebugStore(root: root, recordingID: "call", byteLimit: 1600)
        var encodes = 0
        let jpeg = { encodes += 1; return Data(repeating: 1, count: 1000) }
        try store.append(sample(0), metadata: [:], jpeg: jpeg)
        XCTAssertFalse(store.imagesExhausted)
        try store.append(sample(30), metadata: [:], jpeg: jpeg)
        XCTAssertTrue(store.imagesExhausted)
        try store.append(sample(60), metadata: [:], jpeg: jpeg)
        XCTAssertEqual(encodes, 2)
        let reopened = try SpeakerDebugStore(root: root, recordingID: "call", byteLimit: 1600)
        XCTAssertTrue(reopened.imagesExhausted)
        try reopened.append(sample(90, nil, "no-border"), metadata: [:], jpeg: jpeg)
        XCTAssertEqual(encodes, 2)
        let files = try FileManager.default.contentsOfDirectory(at: store.directory, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.filter { $0.pathExtension == "jpg" }.count, 1)
        XCTAssertEqual(files.filter { $0.pathExtension == "json" }.count, 4)
        let last = try XCTUnwrap(files.filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }.last)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: last)) as? [String: Any])
        XCTAssertTrue(json["image"] is NSNull)
        XCTAssertEqual(json["image_limit_reached"] as? Bool, true)
        XCTAssertTrue((json["result"] as? [String: Any])?["name"] is NSNull)
    }
    func testCleanupUsesDirectoryMtimeSkipsFilesAndSymlinks() throws {
        let home = try root(), root = SpeakerDebugFiles.root(dataRoot: home), now = Date()
        let old = try SpeakerDebugStore(root: root, recordingID: "old").directory
        let fresh = try SpeakerDebugStore(root: root, recordingID: "fresh").directory
        let boundary = try SpeakerDebugStore(root: root, recordingID: "boundary").directory
        let outside = home.appendingPathComponent("recordings/keep")
        let fm = FileManager.default
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: root.appendingPathComponent("file"))
        try fm.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: outside)
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-49 * 3600)], ofItemAtPath: old.path)
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-48 * 3600)], ofItemAtPath: boundary.path)
        XCTAssertEqual(try SpeakerDebugFiles.cleanup(root: root, now: now), 1)
        XCTAssertFalse(fm.fileExists(atPath: old.path))
        for url in [fresh, boundary, outside, root.appendingPathComponent("file"), root.appendingPathComponent("link")] {
            XCTAssertTrue(fm.fileExists(atPath: url.path))
        }
        XCTAssertEqual(try SpeakerDebugFiles.cleanup(root: root, retentionHours: 24, now: now), 1)
        XCTAssertEqual(SpeakerDebugFiles.retentionHours(.nan), 48)
        XCTAssertEqual(SpeakerDebugFiles.retentionHours(-1), 48)
        XCTAssertThrowsError(try SpeakerDebugStore(root: root, recordingID: "link"))
    }
    func testWriteRefreshesDirectoryAgeAndEncodingFailureStillWritesJSON() throws {
        let store = try SpeakerDebugStore(root: root(), recordingID: "call")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -200_000)], ofItemAtPath: store.directory.path)
        try store.append(sample(0), metadata: [:]) { throw SpeakerFiles.error("encode failed") }
        let attrs = try FileManager.default.attributesOfItem(atPath: store.directory.path)
        XCTAssertLessThan(abs(try XCTUnwrap(attrs[.modificationDate] as? Date).timeIntervalSinceNow), 5)
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: store.directory, includingPropertiesForKeys: nil).first)
        XCTAssertEqual(file.pathExtension, "json")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertNotNil(json["image_error"])
    }
    func testOwnNamesFuzzyAndLearnedMarkerCacheUseSameRule() {
        let expected = "Валерий Кузнецов"
        for name in [" ВАЛЕРИЙ КУЗНЕЦОВ ", "Валерий Кузнцов", "алерий Кузнецс", "Валерий Кузн", "алерий Кузнецов", "Валерий Кузнец"] {
            XCTAssertTrue(SpeakerIdentity.matches(name, expected), name)
        }
        XCTAssertTrue(SpeakerIdentity.matches("Федор Петров", "Фёдор Петров"))
        for name in ["", "Анна Иванова", "XOPMIKE CUTED", "Валентин Петров", "Валерий Куз"] {
            XCTAssertFalse(SpeakerIdentity.matches(name, expected), name)
        }
        var filter = SpeakerOwnNameFilter(names: " , Валерий Кузнецов, Alex Smith")
        XCTAssertEqual(filter.apply(to: sample(0, "алерий Кузнецс")).reason, "own-tile")
        XCTAssertNil(filter.apply(to: sample(2, "Alex Smit")).name)
        XCTAssertEqual(filter.apply(to: sample(4, "Борис Петров")).name, "Борис Петров")
        for marker in ["Вы", "Я", "you"] {
            var learned = SpeakerOwnNameFilter()
            XCTAssertNil(learned.apply(to: sample(0, "Фёдор Сидоров (\(marker))")).name)
            let result = learned.apply(to: sample(2, "едор Сидоро"))
            XCTAssertNil(result.name); XCTAssertEqual(result.reason, "own-tile"); XCTAssertEqual(result.conf, 0)
        }
    }
}
