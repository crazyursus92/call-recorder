import XCTest
@testable import LibraryKit

final class VoicesClientTests: XCTestCase {
    /// Поддельный `--voices`: пишет аргументы и stdin в файлы, отвечает заданным JSON и кодом выхода.
    private func fake(reply: String, exit code: Int32 = 0, sleep: Int = 0) -> (VoicesClient, args: URL, input: URL) {
        let dir = Fixtures.tempDir()
        let script = dir.appendingPathComponent("fake.sh")
        let body = """
        #!/bin/sh
        printf '%s' "$*" > "$ARGS_FILE"
        cat > "$IN_FILE"
        \(sleep > 0 ? "sleep \(sleep)" : "")
        printf '%s\\n' '\(reply)'
        exit \(code)
        """
        try! body.write(to: script, atomically: true, encoding: .utf8)
        try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let args = dir.appendingPathComponent("args"), input = dir.appendingPathComponent("in")
        let client = VoicesClient(executable: script, environment: ["ARGS_FILE": args.path, "IN_FILE": input.path, "PATH": "/bin:/usr/bin"], timeout: 5)
        return (client, args, input)
    }

    private func ok(_ result: String) -> String { #"{"schema":1,"ok":true,"result":\#(result),"error":null}"# }
    private func fail(_ code: String, _ extra: String = "") -> String {
        #"{"schema":1,"ok":false,"result":null,"error":{"code":"\#(code)","message":"текст сервиса"\#(extra)}}"#
    }
    private let dir = URL(fileURLWithPath: "/Users/example/Recordings/20261216-120000-ab12")

    func testNamesGoToStdinNotArguments() async throws {
        let (c, args, input) = fake(reply: ok(#"{"person_id":"p1","sample_saved":true,"embedding_status":"ready","refresh_error":null}"#))
        let r = await c.assign(directory: dir, speaker: "s1", target: .newName("Анна Секретная"))
        guard case .success(let o) = r else { return XCTFail("\(r)") }
        XCTAssertEqual(o, AssignOutcome(personID: "p1", sampleSaved: true, embeddingStatus: .ready, refreshError: nil))
        XCTAssertEqual(try String(contentsOf: args), "--voices")
        let sent = try JSONSerialization.jsonObject(with: Data(contentsOf: input)) as! [String: Any]
        XCTAssertEqual(sent["op"] as? String, "assign")
        XCTAssertEqual(sent["name"] as? String, "Анна Секретная")
        XCTAssertEqual(sent["speaker_id"] as? String, "s1")
        XCTAssertEqual(sent["recording_dir"] as? String, dir.path)
        XCTAssertEqual(sent["schema"] as? Int, 1)
        XCTAssertNil(sent["create_new"], "флаг только когда просят создать вопреки совпадению")
        XCTAssertNil(sent["person_id"])
    }

    func testRequestBodies() throws {
        func obj(_ r: VoicesRequest) -> [String: Any] { try! JSONSerialization.jsonObject(with: r.body()) as! [String: Any] }
        XCTAssertEqual(obj(.assign(directory: "/d", speaker: "s1", target: .person("p9"), createNew: false))["person_id"] as? String, "p9")
        XCTAssertEqual(obj(.assign(directory: "/d", speaker: "s1", target: .newName("Пётр"), createNew: true))["create_new"] as? Bool, true)
        let bare = obj(.confirm(directory: "/d", speaker: "s1", target: nil, createNew: false))
        XCTAssertNil(bare["person_id"]); XCTAssertNil(bare["name"]); XCTAssertEqual(bare["op"] as? String, "confirm")
        XCTAssertEqual(obj(.confirm(directory: "/d", speaker: "s1", target: nil, createNew: true))["create_new"] as? Bool, true)
        XCTAssertEqual(obj(.rename(person: "p", name: "Н", aliases: ["а", "б"]))["aliases"] as? [String], ["а", "б"])
        XCTAssertNil(obj(.rename(person: "p", name: "Н", aliases: nil))["aliases"])
        let m = obj(.merge(source: "a", target: "b")); XCTAssertEqual(m["source_id"] as? String, "a"); XCTAssertEqual(m["target_id"] as? String, "b")
        XCTAssertEqual(obj(.delete(person: "p"))["person_id"] as? String, "p")
        let many = (0..<250).map { "/r/\($0)" }
        XCTAssertEqual((obj(.refresh(directories: many))["recording_dirs"] as? [String])?.count, 100, "больше 100 за раз не отправляем")
    }

    func testListParsesPeopleAndSamples() async {
        let json = #"{"people":[{"person_id":"p1","name":"Анна","aliases":["Аня"],"recording_count":3,"samples":[{"recording_id":"20261216-120000-ab12","speaker_id":"s1","track":"system","intervals":[{"start_sec":2.5,"end_sec":9},{"start_sec":5,"end_sec":4}],"clean_seconds":6.5,"source":"manual","model":{"id":"community-1"}}]},{"person_id":"p2"}]}"#
        let (c, _, _) = fake(reply: ok(json))
        guard case .success(let people) = await c.list() else { return XCTFail() }
        XCTAssertEqual(people.count, 1, "запись без имени пропускается")
        XCTAssertEqual(people[0].aliases, ["Аня"])
        XCTAssertEqual(people[0].recordingCount, 3)
        XCTAssertEqual(people[0].samples[0].intervals, [TranscriptInterval(start: 2.5, end: 9)], "некорректный интервал отброшен")
        XCTAssertEqual(people[0].samples[0].source, "manual")
    }

    func testEveryContractCodeHasOwnReadableText() async {
        let codes: [(String, Int32)] = [("invalid_request", 64), ("invalid_recording", 66), ("not_processed", 66), ("not_found", 66),
                                        ("busy", 75), ("storage_error", 1), ("unsupported_schema", 1), ("processing_failed", 1), ("person_exists", 0)]
        var texts = Set<String>()
        for (code, status) in codes {
            let (c, _, _) = fake(reply: fail(code), exit: status)
            guard case .failure(let f) = await c.clear(directory: dir, speaker: "s1") else { return XCTFail(code) }
            XCTAssertEqual(f.code, code)
            XCTAssertFalse(f.userText.contains("текст сервиса"), "для известных кодов — наш текст: \(code)")
            XCTAssertFalse(f.userText.isEmpty)
            texts.insert(f.userText)
        }
        XCTAssertEqual(texts.count, codes.count)
        XCTAssertEqual(VoicesFailure(code: "new_code", message: "Своё пояснение").userText, "Своё пояснение")
        XCTAssertTrue(VoicesFailure(code: "new_code").userText.contains("new_code"))
    }

    func testExitCodeFallbackWithoutJSON() async {
        for (status, code) in [(64, "invalid_request"), (66, "invalid_recording"), (75, "busy"), (1, "storage_error"), (9, "storage_error")] as [(Int32, String)] {
            let (c, _, _) = fake(reply: "not json", exit: status)
            guard case .failure(let f) = await c.list() else { return XCTFail() }
            XCTAssertEqual(f.code, code)
        }
        let (c, _, _) = fake(reply: "not json", exit: 0)
        guard case .failure(let f) = await c.list() else { return XCTFail() }
        XCTAssertEqual(f.code, "storage_error", "успешный код без ответа — тоже ошибка")
    }

    func testPersonExistsCarriesCandidates() async {
        let extra = #","candidates":[{"person_id":"p1","name":"Анна","aliases":["Аня"]},{"name":"без id"}]"#
        let (c, _, _) = fake(reply: fail("person_exists", extra), exit: 0)
        guard case .failure(let f) = await c.assign(directory: dir, speaker: "s1", target: .newName("Анна")) else { return XCTFail() }
        XCTAssertTrue(f.isDuplicate)
        XCTAssertEqual(f.candidates, [PersonCandidate(id: "p1", name: "Анна", aliases: ["Аня"])])
    }

    func testNewerSchemaIsReported() async {
        let (c, _, _) = fake(reply: #"{"schema":2,"ok":true,"result":{},"error":null}"#)
        guard case .failure(let f) = await c.list() else { return XCTFail() }
        XCTAssertEqual(f.code, "unsupported_schema")
    }

    func testTimeoutKillsProcess() async {
        let (base, _, _) = fake(reply: ok("{}"), sleep: 30)
        let c = VoicesClient(executable: base.executable, environment: base.environment, timeout: 0.4)
        let started = Date()
        guard case .failure(let f) = await c.list() else { return XCTFail() }
        XCTAssertEqual(f.code, "timeout")
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testMissingExecutableIsLaunchFailure() async {
        let c = VoicesClient(executable: URL(fileURLWithPath: "/nonexistent/callrecorder"), timeout: 2)
        guard case .failure(let f) = await c.list() else { return XCTFail() }
        XCTAssertEqual(f.code, "launch")
    }

    func testRefreshPartialResult() async {
        let json = #"{"recordings":[{"recording_dir":"/r/20261216-120000-aaaa","error":null},{"recording_dir":"/r/20261216-130000-bbbb","error":{"code":"busy","message":"Запись уже обрабатывается."}},{"recording_dir":"/r/20261216-140000-cccc","error":{"code":"not_processed","message":"x"}}]}"#
        let (c, _, _) = fake(reply: ok(json))
        guard case .success(let items) = await c.refresh(directories: [URL(fileURLWithPath: "/r/a")]) else { return XCTFail() }
        var tally = RefreshTally(total: 5)
        tally.add(items)
        XCTAssertEqual(tally.refreshed, 1)
        XCTAssertEqual(tally.busy, ["20261216-130000-bbbb"])
        XCTAssertEqual(tally.failed, ["20261216-140000-cccc": "not_processed"])
        XCTAssertFalse(tally.isComplete)
        XCTAssertEqual(tally.fraction, 0.6, accuracy: 0.001)
        tally.addBatchFailure([URL(fileURLWithPath: "/r/x1"), URL(fileURLWithPath: "/r/x2")], failure: VoicesFailure(code: "timeout"))
        XCTAssertTrue(tally.isComplete)
        XCTAssertNotNil(tally.batchFailure)
    }
}

final class PeopleLogicTests: XCTestCase {
    private let people = [
        Person(id: "1", name: "Анна Петрова", aliases: ["Аня"], recordingCount: 2),
        Person(id: "2", name: "Пётр Иванов", aliases: [], recordingCount: 5),
        Person(id: "3", name: "Иван Анненков", aliases: ["Ваня"], recordingCount: 1),
    ]

    func testSearchByNameAliasAndYo() {
        XCTAssertEqual(PeopleSearch.rank(people, query: "").map(\.id), ["2", "1", "3"], "без запроса — по числу встреч")
        XCTAssertEqual(PeopleSearch.rank(people, query: "петр").map(\.id), ["2", "1"], "«ё» = «е»; фамилия Петрова тоже подходит")
        XCTAssertEqual(PeopleSearch.rank(people, query: "аня").map(\.id), ["1", "3"], "по псевдониму; начало слова раньше, чем «Ваня»")
        XCTAssertEqual(PeopleSearch.rank(people, query: "ан").first?.id, "1", "начало слова лучше, чем середина")
        XCTAssertEqual(PeopleSearch.rank(people, query: "иван петр").map(\.id), ["2"])
        XCTAssertTrue(PeopleSearch.rank(people, query: "zzz").isEmpty)
    }

    func testDuplicateNamesAndAliases() {
        XCTAssertEqual(NameCheck.existing(named: "  анна   петрова ", in: people).map(\.id), ["1"])
        XCTAssertEqual(NameCheck.existing(named: "АНЯ", in: people).map(\.id), ["1"], "псевдоним тоже считается")
        XCTAssertEqual(NameCheck.existing(named: "Петр Иванов", in: people).map(\.id), ["2"], "«ё» не различает")
        XCTAssertTrue(NameCheck.existing(named: "Анна", in: people).isEmpty, "частичное совпадение — не дубликат")
        XCTAssertTrue(NameCheck.existing(named: "   ", in: people).isEmpty)
        XCTAssertEqual(NameCheck.clean("  Анна   П. "), "Анна П.")
    }

    func testFragmentPicker() {
        let i = { (a: Double, b: Double) in TranscriptInterval(start: a, end: b) }
        XCTAssertNil(FragmentPicker.pick([]))
        XCTAssertNil(FragmentPicker.pick([i(5, 5), i(3, 2)]))
        XCTAssertEqual(FragmentPicker.pick([i(0, 2), i(10, 15), i(20, 23)]), i(10, 15), "самый длинный")
        XCTAssertEqual(FragmentPicker.pick([i(0, 3), i(10, 13)]), i(0, 3), "при равенстве — раньше")
        XCTAssertEqual(FragmentPicker.pick([i(100, 160)]), i(126, 134), "длинный интервал: середина, 8 секунд")
    }

    func testFragmentWindowClamp() {
        XCTAssertNil(FragmentPlayer.window(start: 5, end: 5, duration: 100))
        XCTAssertNil(FragmentPlayer.window(start: 99.9, end: 120, duration: 100))
        let w = FragmentPlayer.window(start: -2, end: 120, duration: 100)
        XCTAssertEqual(w?.0, 0); XCTAssertEqual(w?.1, 100)
        XCTAssertEqual(FragmentPlayer.window(start: 1, end: 3, duration: nil)?.1, 3)
    }

    func testRefreshBatching() {
        let dirs = (0..<250).map { URL(fileURLWithPath: "/r/\($0)") }
        XCTAssertEqual(RefreshPlanner.batches(dirs).map(\.count), [100, 100, 50])
        XCTAssertEqual(RefreshPlanner.batches(dirs, size: 1000).map(\.count), [100, 100, 50], "больше 100 контракт не разрешает")
        XCTAssertEqual(RefreshPlanner.batches([]).count, 0)
        XCTAssertTrue(RefreshTally(total: 0).isComplete)
    }

    func testParticipantsAndPersonFilter() throws {
        let root = Fixtures.tempDir()
        func t(_ speakers: String) -> String { #"{"schema":1,"language":"ru","segments":[{"id":"s-1","start_sec":1,"end_sec":2,"track":"system","speaker_id":"s1","text":"Привет","words":[],"confidence":null}],"speakers":[\#(speakers)]}"# }
        let owner = #"{"id":"owner","track":"mic","name":"Я сам","source":"owner","person_id":null,"intervals":[]}"#
        Fixtures.recording(in: root, id: Fixtures.id(1), processing: Fixtures.allDone, transcript: t(owner + #",{"id":"s1","track":"system","name":"Анна","source":"manual","person_id":"p1","intervals":[{"start_sec":1,"end_sec":2}]},{"id":"s2","track":"system","name":"Борис","source":"screen","person_id":null,"intervals":[{"start_sec":0.5,"end_sec":1}]},{"id":"s3","track":"system","name":null,"intervals":[]}"#))
        Fixtures.recording(in: root, id: Fixtures.id(2), processing: Fixtures.allDone, transcript: t(owner))
        let meetings = MeetingScanner.scan(LibraryFolders(current: root, previous: nil))
        let index = TranscriptTextIndex()
        index.update(meetings)
        let p = index.participants()
        XCTAssertEqual(p[Fixtures.id(1)], [Participant(personID: nil, name: "Борис"), Participant(personID: "p1", name: "Анна")],
                       "владелец не входит; порядок по первому интервалу")
        XCTAssertNil(p[Fixtures.id(2)])
        let match = Set(p.filter { $0.value.contains { $0.personID == "p1" } }.keys)
        let f = MeetingFiltering.apply(meetings, filter: .init(personID: "p1"), textMatches: [], personMatches: match)
        XCTAssertEqual(f.map(\.id), [Fixtures.id(1)])
        XCTAssertEqual(MeetingFiltering.apply(meetings, filter: .init(), textMatches: []).count, 2)
    }

    func testSpeakerInfoExposesPersonAndAssignability() throws {
        let data = #"{"schema":1,"language":"ru","segments":[{"id":"a","start_sec":1,"end_sec":2,"track":"system","speaker_id":"s1","text":"x","words":[],"confidence":null},{"id":"b","start_sec":3,"end_sec":4,"track":"system","speaker_id":null,"text":"y","words":[],"confidence":null},{"id":"c","start_sec":5,"end_sec":6,"track":"mic","speaker_id":"owner","text":"z","words":[],"confidence":null}],"speakers":[{"id":"owner","track":"mic","name":null,"source":"owner","person_id":null,"intervals":[{"start_sec":5,"end_sec":6}]},{"id":"s1","track":"system","name":"Анна","source":"voice-bank","person_id":"p1","confidence":0.7,"coverage":0.5,"intervals":[{"start_sec":1,"end_sec":2}]}]}"#
        let p = TranscriptPresenter.present(try TranscriptLoader.parse(Data(data.utf8)))
        XCTAssertEqual(p.lines.map(\.assignableSpeakerID), ["s1", nil, nil], "реплика без кластера и владелец не назначаются")
        let s1 = p.speakers.first { $0.id == "s1" }
        XCTAssertEqual(s1?.personID, "p1"); XCTAssertEqual(s1?.isGuess, true); XCTAssertEqual(s1?.rawName, "Анна")
        XCTAssertEqual(p.speakers.first { $0.id == "owner" }?.isAssignable, false)
        XCTAssertEqual(p.legend.first { $0.id == "s1" }?.isAssignable, true)
    }
}
