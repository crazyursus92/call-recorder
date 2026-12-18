import XCTest
@testable import LibraryKit

final class MeetingTests: XCTestCase {
    var root: URL!
    override func setUp() { root = Fixtures.tempDir() }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    func load(_ dir: URL) -> MeetingSummary { MeetingLoader.load(dir, folder: .current)! }

    func testMeetingID() {
        XCTAssertTrue(MeetingID.isValid("20261216-120000-ab3z"))
        for bad in ["", "20261216-120000-AB3Z", "20261216-120000-ab3", "2026121-6120000-ab3z", "../20261216-120000-ab3z", "20261216_120000_ab3z"] {
            XCTAssertFalse(MeetingID.isValid(bad), bad)
        }
        XCTAssertNotNil(MeetingID.date("20261216-120000-ab3z"))
    }

    func testMetaFieldsAndSplit() {
        let a = Fixtures.recording(in: root, id: "20261216-120000-aaaa", title: " Планёрка ", split: ["next_id": "20261216-130000-bbbb"])
        let m = load(a)
        XCTAssertEqual(m.title, "Планёрка"); XCTAssertEqual(m.appBundle, "us.zoom.xos"); XCTAssertEqual(m.appName, "Zoom")
        XCTAssertEqual(m.durationSec, 90); XCTAssertEqual(m.split, SplitLinks(previousID: nil, nextID: "20261216-130000-bbbb"))
        XCTAssertEqual(m.status, .notProcessed); XCTAssertTrue(m.hasAudio)
    }

    func testWithoutMetaFallsBackToSessionAndCapture() throws {
        let d = Fixtures.recording(in: root, id: "20261216-120000-aaaa", title: nil, meta: false)
        try #"{"app":"ru.yandex.desktop.telemost","app_name":"Телемост","window_title":null}"#
            .write(to: d.appendingPathComponent("session.json"), atomically: true, encoding: .utf8)
        let m = load(d)
        XCTAssertEqual(m.appName, "Телемост"); XCTAssertEqual(m.durationSec, 90, accuracy: 0.01)
        XCTAssertTrue(m.title.hasPrefix("Встреча "), m.title)
        // совсем без метаданных: приложение «Вручную»
        let bare = Fixtures.recording(in: root, id: "20261216-130000-bbbb", title: nil, meta: false)
        XCTAssertEqual(load(bare).appName, "Вручную")
    }

    func testForeignFoldersAreSkipped() {
        let junk = root.appendingPathComponent("not-a-recording"); try? FileManager.default.createDirectory(at: junk, withIntermediateDirectories: true)
        XCTAssertNil(MeetingLoader.load(junk, folder: .current))
        XCTAssertTrue(MeetingScanner.scan(.init(current: root, previous: nil)).isEmpty)
    }

    func testStatusMatrix() {
        func status(_ p: String?, transcript: String? = nil, finalized: Bool = true, audio: Bool = true) -> ProcessingStatus {
            let id = Fixtures.id(Int.random(in: 0..<100_000))
            return load(Fixtures.recording(in: root, id: id, finalized: finalized, audio: audio, processing: p, transcript: transcript)).status
        }
        XCTAssertEqual(status(nil), .notProcessed)
        XCTAssertEqual(status(nil, finalized: false), .notFinalized)
        XCTAssertEqual(status(nil, audio: false), .notFinalized)
        XCTAssertEqual(status(Fixtures.stages([:])), .queued)
        XCTAssertEqual(status(Fixtures.allDone, transcript: Fixtures.transcript), .ready)
        XCTAssertEqual(status(Fixtures.allDone, transcript: #"{"schema":1,"language":"und","segments":[],"speakers":[]}"#), .noSpeech)
        XCTAssertEqual(status(Fixtures.stages(["transcribe-mic": "failed"], errors: ["transcribe-mic": ("io", "Диск полон")])), .failed("Диск полон"))
        XCTAssertEqual(status(Fixtures.stages(["transcribe-mic": "cancelled"])), .cancelled)
        XCTAssertEqual(status(Fixtures.stages(["transcribe-mic": "blocked"], errors: ["transcribe-mic": ("model_missing", "нет")])),
                       .waitingModel([ModelRef("large-v3-turbo"), ModelRef("community-1")]))
        // running без владельца блокировки — прерванная попытка
        XCTAssertEqual(status(Fixtures.stages(["transcribe-mic": "running"])), .interrupted)
        if case .unsupported(let text) = status(Fixtures.stages([:], schema: 2)) { XCTAssertTrue(text.contains("схема 2")) } else { XCTFail() }
        if case .unsupported = status("{oops") {} else { XCTFail("повреждённый processing.json") }
    }

    func testRunningWhenLockHeldAndReprocessingFlag() throws {
        let d = Fixtures.recording(in: root, id: "20261216-120000-aaaa", processing: Fixtures.stages(["transcribe-mic": "running"]),
                                   transcript: Fixtures.transcript)
        let fd = open(d.appendingPathComponent(".processing.lock").path, O_CREAT | O_RDWR, 0o600)
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        defer { close(fd) }
        XCTAssertTrue(RecordingLockProbe.isHeld(d))
        let m = load(d)
        XCTAssertEqual(m.status, .running(stage: "transcribe-mic", fraction: nil))
        XCTAssertTrue(m.isReprocessing, "старая расшифровка остаётся видимой")
        flock(fd, LOCK_UN)
        XCTAssertFalse(RecordingLockProbe.isHeld(d))
        XCTAssertEqual(load(d).status, .interrupted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("20261216-130000-bbbb/.processing.lock").path))
    }

    func testScanSortsNewestFirstAcrossFoldersAndDeduplicates() {
        let old = Fixtures.tempDir(); defer { try? FileManager.default.removeItem(at: old) }
        for (r, id) in [(root!, "20261216-100000-aaaa"), (old, "20261215-100000-bbbb"), (old, "20261216-100000-aaaa")] {
            let d = Fixtures.recording(in: r, id: id, meta: false)
            // дата берётся из capture.json, поэтому различаем по id только через имя: пишем свой capture
            let started = id.hasPrefix("20261215") ? "2026-12-15T10:00:00+03:00" : "2026-12-16T10:00:00+03:00"
            try! #"{"status":"finalized","started_at":"\#(started)","sample_rate":48000,"frames":48000}"#
                .write(to: d.appendingPathComponent("capture.json"), atomically: true, encoding: .utf8)
        }
        let list = MeetingScanner.scan(.init(current: root, previous: old))
        XCTAssertEqual(list.map(\.id), ["20261216-100000-aaaa", "20261215-100000-bbbb"])
        XCTAssertEqual(list[0].folder, .current, "дубль берётся из текущей папки")
        XCTAssertEqual(list[1].folder, .previous)
    }

    func testSplitChain() {
        func mk(_ id: String, _ prev: String?, _ next: String?) -> MeetingSummary {
            var m = load(Fixtures.recording(in: root, id: id)); m.split = SplitLinks(previousID: prev, nextID: next); return m
        }
        let a = mk("20261216-100000-aaaa", nil, "20261216-110000-bbbb")
        let b = mk("20261216-110000-bbbb", "20261216-100000-aaaa", "20261216-120000-cccc")
        let c = mk("20261216-120000-cccc", "20261216-110000-bbbb", "20261216-130000-gone")
        XCTAssertEqual(SplitChain.parts(of: b.id, in: [c, a, b]).map(\.id), [a.id, b.id, c.id])
        XCTAssertEqual(SplitChain.parts(of: c.id, in: [a, c]).map(\.id), [c.id], "обрыв цепочки: ссылка на отсутствующую запись")
        let loop = mk("20261216-140000-dddd", "20261216-140000-dddd", "20261216-140000-dddd")
        XCTAssertEqual(SplitChain.parts(of: loop.id, in: [loop]).count, 1, "цикл не подвешивает")
    }

    func testFoldersResolveFollowsMainAppRules() {
        let defaults = UserDefaults(suiteName: "lib-\(UUID().uuidString)")!
        let home = Fixtures.tempDir()
        XCTAssertEqual(LibraryFolders.resolve(defaults: defaults, root: home, homeOverridden: false).current.path,
                       home.appendingPathComponent("recordings").standardizedFileURL.path)
        defaults.set("/Volumes/X/Calls", forKey: "recordingsFolder")
        defaults.set("/Volumes/Old", forKey: "recordingsFolderPrevious")
        let f = LibraryFolders.resolve(defaults: defaults, root: home, homeOverridden: false)
        XCTAssertEqual(f.current.path, "/Volumes/X/Calls"); XCTAssertEqual(f.previous?.path, "/Volumes/Old")
        defaults.set("/Volumes/X/Calls", forKey: "recordingsFolderPrevious")
        XCTAssertNil(LibraryFolders.resolve(defaults: defaults, root: home, homeOverridden: false).previous)
        let forced = LibraryFolders.resolve(defaults: defaults, root: home, homeOverridden: true)
        XCTAssertEqual(forced.current.lastPathComponent, "recordings"); XCTAssertNil(forced.previous)
    }

    func testFiveHundredRecordingsLoadFast() {
        for n in 0..<500 {
            Fixtures.recording(in: root, id: Fixtures.id(n), title: "Встреча \(n)", processing: Fixtures.allDone, transcript: Fixtures.transcript)
        }
        let t0 = Date()
        let list = MeetingScanner.scan(.init(current: root, previous: nil))
        let scan = Date().timeIntervalSince(t0)
        XCTAssertEqual(list.count, 500)
        let index = TranscriptTextIndex()
        let t1 = Date()
        XCTAssertEqual(index.update(list), 500)
        let idx = Date().timeIntervalSince(t1)
        XCTAssertEqual(index.update(list), 0, "повторно файлы не читаются")
        let t2 = Date()
        XCTAssertEqual(index.matches(query: "начнём").count, 500)
        print("LIBRARY500 scan=\(Int(scan * 1000))ms index=\(Int(idx * 1000))ms search=\(Int(Date().timeIntervalSince(t2) * 1000))ms")
        XCTAssertLessThan(scan, 2.0)
    }

    func testFilteringAndSearch() {
        let a = load(Fixtures.recording(in: root, id: "20261216-100000-aaaa", title: "Бюджет Q4", processing: Fixtures.allDone, transcript: Fixtures.transcript))
        let b = load(Fixtures.recording(in: root, id: "20261216-110000-bbbb", title: "Найм", app: "ru.yandex.desktop.telemost", appName: "Телемост"))
        let index = TranscriptTextIndex(); index.update([a, b])
        func ids(_ q: String, app: String? = nil) -> [String] {
            MeetingFiltering.apply([a, b], filter: .init(query: q, appBundle: app), textMatches: index.matches(query: q)).map(\.id)
        }
        XCTAssertEqual(ids(""), [a.id, b.id])
        XCTAssertEqual(ids("БЮДЖЕТ"), [a.id], "по названию без учёта регистра")
        XCTAssertEqual(ids("давайте начнем"), [a.id], "по тексту, «ё» = «е»")
        XCTAssertEqual(ids("нет такого"), [])
        XCTAssertEqual(ids("", app: "ru.yandex.desktop.telemost"), [b.id])
        XCTAssertEqual(ids("давайте", app: "ru.yandex.desktop.telemost"), [])
        XCTAssertEqual(MeetingFiltering.apps([a, b]).map(\.name), ["Zoom", "Телемост"])
    }

    func testSearchFindsAnalysisResultsAndRefreshesWhenTheyChange() throws {
        let dir = Fixtures.recording(in: root, id: "20261216-120000-cccc", title: "Планёрка", processing: Fixtures.allDone, transcript: Fixtures.transcript)
        let meeting = load(dir)
        let index = TranscriptTextIndex()
        index.update([meeting])
        XCTAssertTrue(index.matches(query: "ozon").isEmpty)
        let analysis = #"{"schema":1,"results":[{"template":"decisions","service":"x","created_at":"2026-12-16T12:00:00Z","transcript_sha256":"a","text":"С Ozon решили перенести поставку."}]}"#
        try Data(analysis.utf8).write(to: dir.appendingPathComponent("analysis.json"))
        XCTAssertEqual(index.update([meeting]), 1, "итоги изменились — запись перечитана")
        XCTAssertEqual(index.matches(query: "OZON поставку"), [meeting.id])
        XCTAssertEqual(index.matches(query: "начнём ozon"), [meeting.id], "слова из расшифровки и итогов вместе")
    }
}
