import Darwin
import XCTest
@testable import LibraryKit

final class ModelCatalogTests: XCTestCase {
    var root: URL!
    override func setUp() { root = Fixtures.tempDir() }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    var models: URL { root.appendingPathComponent("models", isDirectory: true) }
    func load() -> ModelsState { ModelCatalog.load(root: root) }
    func write(_ name: String, _ text: String) {
        try! FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        try! text.write(to: models.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    /// Поддельный комплект: каталог версии с inventory.json; active — указатель на эту версию.
    @discardableResult
    func kit(_ id: String, _ revision: String, engine: String? = nil,
             files: [String: Int64] = ["coreml/model.mil": 100, "tokenizer/tokenizer.json": 50],
             inventory: String? = nil, active: Bool = false) -> URL {
        let dir = models.appendingPathComponent("\(engine ?? ModelRef(id).engine)/\(id)/\(revision)", isDirectory: true)
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let text = inventory ?? #"{"revision":"\#(revision)","files":{\#(files.map { "\"\($0.key)\":\($0.value)" }.joined(separator: ","))}}"#
        try! text.write(to: dir.appendingPathComponent("inventory.json"), atomically: true, encoding: .utf8)
        if active {
            try! #"{"schema":1,"revision":"\#(revision)"}"#
                .write(to: dir.deletingLastPathComponent().appendingPathComponent("active.json"), atomically: true, encoding: .utf8)
        }
        return dir
    }

    static func sha(_ c: Character) -> String { String(repeating: c, count: 40) }
    var newRev: String { Self.sha("9") + "-" + String(ModelCatalog.whisperRevision.suffix(40)) }

    // MARK: Пустой диск и встроенные модели

    func testEmptyRootGivesBuiltinsAndMissing() {
        let s = load()
        XCTAssertTrue(s.installed.isEmpty)
        XCTAssertEqual(s.available.map(\.ref.id), ["large-v3-turbo", "large-v3", "community-1"])
        XCTAssertEqual(s.available.map(\.kind), [.builtin, .builtin, .builtin])
        XCTAssertTrue(s.available.allSatisfy { $0.revision == nil })
        XCTAssertEqual(s.available[0].sizeBytes, 614 * 1024 * 1024)
        XCTAssertEqual(s.available[2].sizeBytes, 22 * 1024 * 1024)
        XCTAssertEqual(s.selectedASR, ModelRef("large-v3-turbo"))
        XCTAssertEqual(s.missing, [ModelRef("large-v3-turbo"), ModelRef("community-1")])
        XCTAssertEqual(s.missingSizeText, "около 0,6 ГБ")
        XCTAssertNil(s.checkedAt)
        XCTAssertEqual(s.unsupportedCount, 0)
    }

    func testInstalledSizesActiveAndMissing() {
        kit("large-v3-turbo", ModelCatalog.whisperRevision)
        kit("large-v3", ModelCatalog.whisperRevision)
        kit("community-1", ModelCatalog.fluidRevision)
        let s = load()
        XCTAssertEqual(s.installed.count, 3)
        XCTAssertTrue(s.installed.allSatisfy(\.isActive), "прежняя установка без active.json рабочая")
        let turbo = s.installed.first { $0.ref.id == "large-v3-turbo" }!
        XCTAssertEqual(turbo.sizeBytes, 150)
        XCTAssertNotNil(turbo.installedAt)
        XCTAssertTrue(s.missing.isEmpty)
        XCTAssertEqual(s.missingSizeText, "")
        XCTAssertTrue(s.available.isEmpty, "всё известное уже установлено")
    }

    func testActivePointerAndOldVersion() {
        let other = Self.sha("a") + "-" + Self.sha("b")
        kit("large-v3-turbo", ModelCatalog.whisperRevision)
        kit("large-v3-turbo", other, active: true)
        let s = load()
        let kits = s.installed.filter { $0.ref.id == "large-v3-turbo" }
        XCTAssertEqual(kits.count, 2)
        XCTAssertEqual(kits.first { $0.isActive }?.revision, other)
        XCTAssertFalse(kits.first { $0.revision == ModelCatalog.whisperRevision }!.isActive)
        XCTAssertTrue(s.available.allSatisfy { $0.ref.id != "large-v3-turbo" }, "встроенная версия уже на диске")
        XCTAssertEqual(s.missing, [ModelRef("community-1")])
    }

    func testActiveFallbackWithoutPointer() throws {
        let fm = FileManager.default
        let other = Self.sha("a") + "-" + Self.sha("b")
        // встроенная версия главнее другой, даже если другая новее
        let old = kit("large-v3-turbo", ModelCatalog.whisperRevision)
        kit("large-v3-turbo", other)
        try fm.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: old.path)
        XCTAssertEqual(load().installed.first { $0.isActive }?.revision, ModelCatalog.whisperRevision)
        // только чужие версии: самая свежая по дате каталога, при равной дате — большее имя
        let a = kit("large-v3", Self.sha("a") + "-" + Self.sha("b"))
        let b = kit("large-v3", Self.sha("c") + "-" + Self.sha("d"))
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        try fm.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: a.path)
        try fm.setAttributes([.modificationDate: t], ofItemAtPath: b.path)
        XCTAssertEqual(load().installed.first { $0.ref.id == "large-v3" && $0.isActive }?.revision, Self.sha("c") + "-" + Self.sha("d"))
        let c = kit("large-v3", Self.sha("e") + "-" + Self.sha("f"))
        try fm.setAttributes([.modificationDate: t], ofItemAtPath: c.path)
        XCTAssertEqual(load().installed.first { $0.ref.id == "large-v3" && $0.isActive }?.revision, Self.sha("e") + "-" + Self.sha("f"))
        // community-1 с чужой версией не используется: формат привязан к программе
        kit("community-1", Self.sha("e"))
        XCTAssertFalse(load().installed.first { $0.ref.id == "community-1" }!.isActive)
    }

    func testActivePointerBrokenOrDangling() {
        kit("large-v3-turbo", ModelCatalog.whisperRevision)
        let idDir = models.appendingPathComponent("whisperkit/large-v3-turbo", isDirectory: true)
        func pointer(_ text: String) {
            try! text.write(to: idDir.appendingPathComponent("active.json"), atomically: true, encoding: .utf8)
        }
        for bad in ["{oops", #"{"schema":2,"revision":"\#(Self.sha("e") + "-" + Self.sha("f"))"}"#,
                    #"{"schema":1,"revision":"мусор"}"#, #"{"schema":1,"revision":""}"#,
                    #"{"schema":1,"revision":"\#(Self.sha("e") + "-" + Self.sha("f"))"}"#] {   // версии нет на диске
            pointer(bad)
            XCTAssertEqual(load().installed.first { $0.isActive }?.revision, ModelCatalog.whisperRevision, bad)
        }
        // inventory с чужой версией: комплект показываем, но не используем
        kit("large-v3", ModelCatalog.whisperRevision, inventory: #"{"revision":"чужая","files":{}}"#)
        let s = load()
        XCTAssertEqual(s.installed.filter { $0.ref.id == "large-v3" }.count, 1)
        XCTAssertFalse(s.installed.first { $0.ref.id == "large-v3" }!.isActive)
    }

    // MARK: Выбор модели

    func testSelectWritesSettings() throws {
        try ModelCatalog.select(ModelRef("large-v3"), root: root)
        let obj = try JSONSerialization.jsonObject(with: Data(contentsOf: models.appendingPathComponent("settings.json"))) as? [String: Any]
        XCTAssertEqual(obj?["schema"] as? Int, 1)
        XCTAssertEqual(obj?["asr_model"] as? String, "large-v3")
        XCTAssertEqual(load().selectedASR, ModelRef("large-v3"))
        XCTAssertEqual(load().missing, [ModelRef("large-v3"), ModelRef("community-1")])
        XCTAssertEqual(load().missingSizeText, "около 0,9 ГБ")
        XCTAssertThrowsError(try ModelCatalog.select(ModelRef("../evil"), root: root))
        XCTAssertThrowsError(try ModelCatalog.select(ModelRef("community-1"), root: root))
        XCTAssertThrowsError(try ModelCatalog.select(ModelRef(""), root: root))
        // новую модель можно выбрать заранее: баннер предложит её скачать
        try ModelCatalog.select(ModelRef("openai_whisper-large-v4_626MB"), root: root)
        let s = load()
        XCTAssertEqual(s.missing, [ModelRef("openai_whisper-large-v4_626MB"), ModelRef("community-1")])
        XCTAssertEqual(s.missingSizeText, "около 0,6 ГБ")
    }

    func testSelectKeepsUnknownFields() throws {
        write("settings.json", #"{"schema":1,"asr_model":"large-v3-turbo","asr_by_language":{"en":"large-v3"}}"#)
        try ModelCatalog.select(ModelRef("large-v3"), root: root)
        let data = try Data(contentsOf: models.appendingPathComponent("settings.json"))
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(saved["asr_model"] as? String, "large-v3")
        XCTAssertEqual(saved["asr_by_language"] as? [String: String], ["en": "large-v3"])
    }

    func testUntrustedSettingsFallBackToTurbo() {
        kit("large-v3-turbo", ModelCatalog.whisperRevision)
        for bad in ["{oops", "[]", "null", #"{"schema":2,"asr_model":"large-v3"}"#, #"{"schema":1,"asr_model":"community-1"}"#,
                    #"{"schema":1,"asr_model":"../evil"}"#, #"{"schema":1,"asr_model":"a/b"}"#, #"{"schema":1}"#,
                    #"{"schema":1,"asr_model":""}"#, #"{"schema":1,"asr_model":"\#(String(repeating: "a", count: 129))"}"#] {
            write("settings.json", bad)
            XCTAssertEqual(load().selectedASR, ModelRef("large-v3-turbo"), bad)
        }
        write("settings.json", #"{"schema":1,"asr_model":"openai_whisper-large-v4_626MB"}"#)
        XCTAssertEqual(load().selectedASR, ModelRef("openai_whisper-large-v4_626MB"))
    }

    // MARK: Каталог проверки обновлений

    func testCatalogUpdatesAndNew() {
        kit("large-v3-turbo", ModelCatalog.whisperRevision)
        write("catalog.json", #"{"schema":1,"checked_at":"2026-12-17T15:00:00Z","unsupported_count":2,"models":["#
            + #"{"id":"large-v3-turbo","title":"Whisper large-v3-turbo","revision":"\#(newRev)","size_bytes":627000000,"kind":"update"},"#
            + #"{"id":"openai_whisper-large-v4_626MB","title":"чужое название","revision":"\#(newRev)","size_bytes":650000000,"kind":"new"}]}"#)
        let s = load()
        XCTAssertEqual(s.checkedAt, ISO8601DateFormatter().date(from: "2026-12-17T15:00:00Z"))
        XCTAssertEqual(s.unsupportedCount, 2)
        XCTAssertEqual(s.available.map(\.ref.id), ["large-v3", "community-1", "large-v3-turbo", "openai_whisper-large-v4_626MB"])
        XCTAssertEqual(s.available.map(\.kind), [.builtin, .builtin, .update, .new])
        XCTAssertEqual(s.available[2].revision, newRev)
        XCTAssertEqual(s.available[2].sizeBytes, 627000000)
        XCTAssertEqual(s.available[3].ref.title, "Whisper large-v4 (626 МБ)")
        XCTAssertEqual(s.available[3].sizeBytes, 650000000)
        XCTAssertEqual(s.missing, [ModelRef("community-1")])
        XCTAssertEqual(s.missingSizeText, "около 22 МБ")
    }

    func testUntrustedCatalogIsIgnored() {
        kit("large-v3-turbo", ModelCatalog.whisperRevision)
        kit("large-v3", ModelCatalog.whisperRevision)
        kit("community-1", ModelCatalog.fluidRevision)
        for bad in ["{oops", "[]", "null", #"{"schema":2,"checked_at":"2026-12-17T15:00:00Z","unsupported_count":5,"models":[]}"#,
                    #"{"schema":1,"checked_at":"не дата","unsupported_count":-3,"models":[]}"#] {
            write("catalog.json", bad)
            let s = load()
            XCTAssertNil(s.checkedAt, bad)
            XCTAssertEqual(s.unsupportedCount, 0, bad)
            XCTAssertTrue(s.available.isEmpty, bad)
        }
    }

    func testWeirdCatalogEntriesSkipped() {
        write("catalog.json", #"{"schema":1,"unsupported_count":-3,"models":["#
            + #"{"id":"../evil","revision":"\#(newRev)","size_bytes":1,"kind":"new"},"#
            + #"{"id":"a/b","revision":"\#(newRev)","size_bytes":1,"kind":"new"},"#
            + #"{"id":".hidden","revision":"\#(newRev)","size_bytes":1,"kind":"new"},"#
            + #"{"id":"openai_whisper-x_1MB","revision":"мусор","size_bytes":1,"kind":"new"},"#
            + #"{"id":"openai_whisper-x_1MB","revision":"\#(newRev)","size_bytes":1,"kind":"future"},"#
            + #"{"id":"openai_whisper-x_1MB","revision":"\#(newRev)","size_bytes":1,"kind":"builtin"},"#
            + #"{"id":"openai_whisper-x_1MB","revision":"\#(newRev)","size_bytes":-5,"kind":"new"},"#
            + #"{"id":"openai_whisper-x_1MB","revision":"\#(newRev)","size_bytes":10,"kind":"new"},"#
            + #"{"id":"openai_whisper-large-v4","revision":"\#(newRev)","kind":"new"}]}"#)
        let s = load()
        XCTAssertEqual(s.unsupportedCount, 0)
        let new = s.available.filter { $0.kind == .new }
        XCTAssertEqual(new.map(\.ref.id), ["openai_whisper-x_1MB", "openai_whisper-large-v4"])
        XCTAssertNil(new[0].sizeBytes, "отрицательный размер не показываем")
        XCTAssertEqual(new[1].ref.title, "Whisper large-v4")
    }

    // MARK: Недоверенные файлы на диске

    func testBrokenInventoryStillCountsAsKit() {
        kit("large-v3-turbo", ModelCatalog.whisperRevision, inventory: "{oops")
        kit("large-v3", ModelCatalog.whisperRevision, inventory: #"{"schema":9,"files":"нет"}"#)
        kit("community-1", ModelCatalog.fluidRevision, files: ["a": Int64.max, "b": Int64.max])
        let s = load()
        XCTAssertEqual(s.installed.count, 3)
        XCTAssertEqual(s.installed.first { $0.ref.id == "large-v3-turbo" }?.sizeBytes, 0)
        XCTAssertFalse(s.installed.first { $0.ref.id == "large-v3-turbo" }!.isActive)
        XCTAssertEqual(s.installed.first { $0.ref.id == "large-v3" }?.sizeBytes, 0)
        XCTAssertEqual(s.installed.first { $0.ref.id == "community-1" }?.sizeBytes, 2 * (1 << 40), "огромные числа не переполняют сумму")
        XCTAssertTrue(s.missing.isEmpty)
    }

    func testSymlinksAreSkipped() throws {
        let fm = FileManager.default
        kit("large-v3-turbo", ModelCatalog.whisperRevision)
        let real = root.appendingPathComponent("settings-real.json")
        try #"{"schema":1,"asr_model":"large-v3"}"#.write(to: real, atomically: true, encoding: .utf8)
        // ссылки вместо settings.json, catalog.json и active.json
        try fm.createSymbolicLink(at: models.appendingPathComponent("settings.json"), withDestinationURL: real)
        try fm.createSymbolicLink(at: models.appendingPathComponent("catalog.json"), withDestinationURL: real)
        let idDir = models.appendingPathComponent("whisperkit/large-v3-turbo", isDirectory: true)
        try fm.createSymbolicLink(at: idDir.appendingPathComponent("active.json"), withDestinationURL: real)
        // ссылка вместо inventory.json, каталога версии и каталога модели; битая ссылка
        let rev = models.appendingPathComponent("whisperkit/large-v3/rev1", isDirectory: true)
        try fm.createDirectory(at: rev, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: rev.appendingPathComponent("inventory.json"), withDestinationURL: real)
        try fm.createSymbolicLink(at: models.appendingPathComponent("whisperkit/large-v3/linked"), withDestinationURL: rev)
        try fm.createSymbolicLink(at: models.appendingPathComponent("whisperkit/large-v3/dangling"),
                                  withDestinationURL: root.appendingPathComponent("нет-такого"))
        try fm.createSymbolicLink(at: models.appendingPathComponent("whisperkit/community-1"),
                                  withDestinationURL: models.appendingPathComponent("whisperkit/large-v3"))
        let s = load()
        XCTAssertEqual(s.selectedASR, ModelRef("large-v3-turbo"))
        XCTAssertNil(s.checkedAt)
        XCTAssertEqual(s.installed.map(\.ref.id), ["large-v3-turbo"])
        XCTAssertTrue(s.installed[0].isActive, "указатель-ссылка пропущен, работает встроенная версия")
        XCTAssertEqual(s.missing, [ModelRef("community-1")])
    }

    func testHugeAndSpecialFilesAreNotRead() throws {
        let fm = FileManager.default
        kit("large-v3-turbo", ModelCatalog.whisperRevision)
        func sparse(_ url: URL, size: UInt64) throws {
            fm.createFile(atPath: url.path, contents: nil)
            let h = try FileHandle(forWritingTo: url)
            try h.truncate(atOffset: size)
            try h.close()
        }
        // огромный catalog.json и inventory.json (2 ГиБ, разреженные): окно не читает их целиком
        try sparse(models.appendingPathComponent("catalog.json"), size: 2 << 30)
        let hugeKit = models.appendingPathComponent("whisperkit/large-v3/rev2", isDirectory: true)
        try fm.createDirectory(at: hugeKit, withIntermediateDirectories: true)
        try sparse(hugeKit.appendingPathComponent("inventory.json"), size: 2 << 30)
        // каталог вместо inventory.json
        try fm.createDirectory(at: models.appendingPathComponent("whisperkit/large-v3/rev3/inventory.json"), withIntermediateDirectories: true)
        // FIFO вместо settings.json: чтение не должно зависнуть
        XCTAssertEqual(mkfifo(models.appendingPathComponent("settings.json").path, 0o600), 0)
        let s = load()
        XCTAssertEqual(s.selectedASR, ModelRef("large-v3-turbo"))
        XCTAssertNil(s.checkedAt)
        XCTAssertEqual(s.installed.map(\.revision), ["rev2", ModelCatalog.whisperRevision])
        XCTAssertEqual(s.installed.first { $0.revision == "rev2" }?.sizeBytes, 0)
    }

    func testWeirdDirectoriesAreSkipped() throws {
        let fm = FileManager.default
        let engine = models.appendingPathComponent("whisperkit", isDirectory: true)
        // скрытый каталог недокачанной установки, файл вместо каталога, недопустимое имя, чужой движок
        let hidden = engine.appendingPathComponent(".install-uuid/rev", isDirectory: true)
        try fm.createDirectory(at: hidden, withIntermediateDirectories: true)
        try "{}".write(to: hidden.appendingPathComponent("inventory.json"), atomically: true, encoding: .utf8)
        try "x".write(to: engine.appendingPathComponent("plain-file"), atomically: true, encoding: .utf8)
        let bad = engine.appendingPathComponent("bad id/rev", isDirectory: true)
        try fm.createDirectory(at: bad, withIntermediateDirectories: true)
        try "{}".write(to: bad.appendingPathComponent("inventory.json"), atomically: true, encoding: .utf8)
        kit("community-1", ModelCatalog.fluidRevision, engine: "whisperkit")
        try fm.createDirectory(at: engine.appendingPathComponent("large-v3/rev-empty"), withIntermediateDirectories: true)
        XCTAssertTrue(load().installed.isEmpty)
        // скрытая версия внутри нормальной модели
        kit("large-v3-turbo", ModelCatalog.whisperRevision)
        let partial = engine.appendingPathComponent("large-v3-turbo/.partial", isDirectory: true)
        try fm.createDirectory(at: partial, withIntermediateDirectories: true)
        try "{}".write(to: partial.appendingPathComponent("inventory.json"), atomically: true, encoding: .utf8)
        XCTAssertEqual(load().installed.count, 1)
    }

    func testIsInstalledIgnoresHiddenAndLinks() throws {
        let fm = FileManager.default
        let m = ModelRef("large-v3-turbo")
        let idDir = models.appendingPathComponent("whisperkit/large-v3-turbo", isDirectory: true)
        let hidden = idDir.appendingPathComponent(".partial", isDirectory: true)
        try fm.createDirectory(at: hidden, withIntermediateDirectories: true)
        try "{}".write(to: hidden.appendingPathComponent("inventory.json"), atomically: true, encoding: .utf8)
        XCTAssertFalse(ModelStore.isInstalled(m, root: root), "недокачанная установка — не комплект")
        let rev = idDir.appendingPathComponent("rev1", isDirectory: true)
        try fm.createDirectory(at: rev, withIntermediateDirectories: true)
        let inventory = rev.appendingPathComponent("inventory.json")
        try "{}".write(to: inventory, atomically: true, encoding: .utf8)
        XCTAssertTrue(ModelStore.isInstalled(m, root: root))
        try fm.removeItem(at: inventory)
        try fm.createSymbolicLink(at: inventory, withDestinationURL: hidden.appendingPathComponent("inventory.json"))
        XCTAssertFalse(ModelStore.isInstalled(m, root: root), "ссылка вместо файла — не комплект")
    }

    // MARK: Имена, размеры, подписи

    func testShortRevision() {
        XCTAssertEqual(ModelCatalog.shortRevision(ModelCatalog.whisperRevision), "0f63a78")
        XCTAssertEqual(ModelCatalog.shortRevision("abc"), "abc")
        XCTAssertEqual(ModelCatalog.shortRevision(""), "")
    }

    func testModelRefTitlesAndSizes() {
        XCTAssertEqual(ModelRef("openai_whisper-large-v4_626MB").title, "Whisper large-v4 (626 МБ)")
        XCTAssertEqual(ModelRef("openai_whisper-large-v4_626MB").sizeText, "около 0,6 ГБ")
        XCTAssertEqual(ModelRef("openai_whisper-large-v3-v20240930_626MB").title, "Whisper large-v3-v20240930 (626 МБ)")
        XCTAssertEqual(ModelRef("openai_whisper-tiny").title, "Whisper tiny")
        XCTAssertEqual(ModelRef("openai_whisper-tiny").sizeText, "несколько ГБ")
        XCTAssertEqual(ModelRef("large-v3-turbo").title, "Whisper large-v3-turbo")
        XCTAssertEqual(ModelRef("large-v3-turbo").sizeText, "около 0,6 ГБ")
        XCTAssertEqual(ModelRef("large-v3").sizeText, "около 0,9 ГБ")
        XCTAssertEqual(ModelRef("community-1").title, "Разделение собеседников")
        XCTAssertEqual(ModelRef("community-1").sizeText, "около 22 МБ")
        XCTAssertEqual(ModelRef("openai_whisper-").title, "openai_whisper-")
        XCTAssertEqual(ModelRef("openai_whisper-_626MB").title, "openai_whisper-_626MB")
        XCTAssertEqual(ModelRef("openai_whisper-x_0MB").title, "Whisper x_0MB")
        XCTAssertEqual(ModelRef("openai_whisper-x_abcMB").title, "Whisper x_abcMB")
        XCTAssertEqual(ModelRef("странное").title, "странное")
        XCTAssertEqual(ModelRef("странное").sizeText, "несколько ГБ")
        XCTAssertEqual(Formatting.modelSize(megabytes: 22), "около 22 МБ")
        XCTAssertEqual(Formatting.modelSize(megabytes: 636), "около 0,6 ГБ")
        XCTAssertEqual(Formatting.modelSize(megabytes: 0), "около 0 МБ")
        XCTAssertEqual(Formatting.modelSize(megabytes: -5), "около 0 МБ")
    }

    func testIsValidID() {
        XCTAssertTrue(ModelRef.isValidID("openai_whisper-large-v4_626MB"))
        XCTAssertTrue(ModelRef.isValidID("a.b_c-d1"))
        XCTAssertTrue(ModelRef.isValidID(String(repeating: "a", count: 128)))
        for bad in ["", ".hidden", "../x", "a/b", "a b", "русский", "a\tb", String(repeating: "a", count: 129)] {
            XCTAssertFalse(ModelRef.isValidID(bad), bad)
        }
    }

    func testStageTitles() {
        XCTAssertEqual(Formatting.stageTitle("check-models"), "проверка обновлений")
        XCTAssertEqual(Formatting.stageTitle("remove-model"), "удаление модели")
        XCTAssertEqual(Formatting.stageTitle("install-model"), "загрузка модели")
    }

    func testCardHintUsesRecordingModel() {
        let dir = Fixtures.recording(in: root, id: "20261216-120000-aaaa",
            processing: Fixtures.stages(["transcribe-mic": "blocked"], asr: "openai_whisper-large-v4_626MB",
                                        errors: ["transcribe-mic": ("model_missing", "нет модели")]))
        let m = MeetingLoader.load(dir, folder: .current)!
        XCTAssertEqual(m.status, .waitingModel([ModelRef("openai_whisper-large-v4_626MB"), ModelRef("community-1")]))
    }
}