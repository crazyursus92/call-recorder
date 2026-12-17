import Darwin
import XCTest
@testable import CallRecorder

@MainActor
final class LibraryProcessTests: XCTestCase {
    func testLibraryHasItsOwnWindowSlotAndEnvironment() {
        XCTAssertEqual(WindowLauncher.slot(for: WindowProcess.libraryArg), "library")
        XCTAssertNotEqual(WindowLauncher.slot(for: WindowProcess.libraryArg), WindowLauncher.slot(for: WindowProcess.controlArg))
        XCTAssertNotEqual(WindowLauncher.slot(for: WindowProcess.libraryArg), WindowLauncher.slot(for: WindowProcess.settingsArg))
        XCTAssertEqual(WindowProcess.libraryArg, "--library")
        // Окно библиотеки получает токен и pid основного процесса, как остальные окна: закрывается вместе с ним.
        let env = WindowLauncher.childEnvironment(base: [:], token: "T", parent: 4242)
        XCTAssertEqual(env[ControlMessage.tokenEnv], "T")
        XCTAssertEqual(env[ParentWatch.pidEnv], "4242")
        // `--library` не режим WindowApp: тот же основной процесс его не принимает за настройки/онбординг/управление.
        XCTAssertNotEqual(WindowProcess.requested, WindowProcess.libraryArg)
    }

    func testRequestToOpenLibraryCarriesModelsOrMeeting() {
        XCTAssertEqual(WindowLauncher.libraryRequest(extra: [WindowProcess.modelsArg], token: "T"), ["models": "1", "token": "T"])
        XCTAssertEqual(WindowLauncher.libraryRequest(extra: ["20261216-120000-ab3z"], token: "T"),
                       ["id": "20261216-120000-ab3z", "token": "T"])
        XCTAssertNil(WindowLauncher.libraryRequest(extra: [], token: "T"))
    }

    func testModelsMenuTitleFollowsDisk() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("models-menu-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func put(_ path: String, _ text: String = "{}") throws {
            let url = root.appendingPathComponent("models/" + path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        let absent = "Модели… (не установлены)"
        XCTAssertEqual(StatusMenu.modelsTitle(root: root), absent)
        try put("whisperkit/large-v3-turbo/r1/inventory.json")
        XCTAssertEqual(StatusMenu.modelsTitle(root: root), absent, "нет разделения собеседников")
        try put("fluidaudio/community-1/r1/inventory.json")
        XCTAssertEqual(StatusMenu.modelsTitle(root: root), "Модели…")
        try put("settings.json", #"{"schema":1,"asr_model":"large-v3"}"#)
        XCTAssertEqual(StatusMenu.modelsTitle(root: root), absent, "выбранная модель не установлена")
        for broken in ["не json", #"{"schema":1,"asr_model":"../../x"}"#, #"{"schema":1,"asr_model":".."}"#] {
            try put("settings.json", broken)
            XCTAssertEqual(StatusMenu.modelsTitle(root: root), "Модели…", broken)
        }
    }

    func testLoaderFailsCleanlyWithoutRuntime() {
        // В тестовом процессе рядом нет libLibraryRuntime.dylib: ошибка, а не падение.
        XCTAssertEqual(LibraryLoader.run(arguments: ["--library"]), 1)
    }
}
