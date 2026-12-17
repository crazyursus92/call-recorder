import Foundation

/// Запуск `CallRecorder --process` и `--install-model` из окна библиотеки. Все обращения — с главного потока.
/// Прогресс идёт из JSON Lines на stdout; отмена — SIGINT; при выходе окна дочерний процесс получает SIGTERM
/// (приостановка: этап остаётся `pending`, состояние на диске цело).
public final class ProcessRunner {
    public enum StartResult: Equatable { case started, busy, alreadyRunning, failed(String) }
    public struct Outcome: Equatable {
        public var code: Int32
        public var cancelled: Bool
        public var lastEvent: ProgressEvent?
        public var meaning: Meaning
        public enum Meaning: Equatable { case succeeded, failed, modelMissing, busy, cancelled, interrupted }
    }

    public let executable: URL
    public var environment: [String: String]
    public private(set) var activeDirectory: URL?
    public private(set) var activeLabel: String?
    public var onEvent: ((ProgressEvent) -> Void)?
    public var onExit: ((Outcome) -> Void)?
    private var process: Process?
    private var cancelRequested = false
    private var last: ProgressEvent?

    public init(executable: URL, environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.executable = executable
        self.environment = environment
    }

    public var isRunning: Bool { process?.isRunning == true }

    public static func arguments(directory: URL, fromStage: String?) -> [String] {
        ["--process", directory.path] + (fromStage.map { ["--from-stage", $0] } ?? [])
    }

    public func startProcessing(directory: URL, fromStage: String?) -> StartResult {
        guard !isRunning else { return .alreadyRunning }
        // Обработку уже ведёт очередь или другое окно: вторую не запускаем.
        guard !RecordingLockProbe.isHeld(directory) else { return .busy }
        activeDirectory = directory
        return launch(Self.arguments(directory: directory, fromStage: fromStage), label: directory.lastPathComponent)
    }

    /// Загрузка модели. `revision == nil` — встроенная версия; новая модель ставится только с точной версией.
    public func installModel(_ model: ModelRef, revision: String? = nil) -> StartResult {
        guard !isRunning else { return .alreadyRunning }
        activeDirectory = nil
        return launch(["--install-model", model.id] + (revision.map { ["--revision", $0] } ?? []), label: model.id)
    }

    /// «Проверить обновления»: читает только списки файлов, модели не скачивает; пишет catalog.json.
    public func checkModels() -> StartResult {
        guard !isRunning else { return .alreadyRunning }
        activeDirectory = nil
        return launch(["--check-models"], label: "check-models")
    }

    /// Удаление установленного комплекта; версия обязательна. Занятый обработкой комплект не удаляется (код `model_busy`).
    public func removeModel(_ model: ModelRef, revision: String) -> StartResult {
        guard !isRunning else { return .alreadyRunning }
        activeDirectory = nil
        return launch(["--remove-model", model.id, revision], label: model.id)
    }

    private func launch(_ arguments: [String], label: String) -> StartResult {
        let p = Process()
        p.executableURL = executable
        p.arguments = arguments
        p.environment = environment
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice   // текст реплик и диагностика нам не нужны
        var parser = ProgressParser()
        let group = DispatchGroup()
        group.enter()
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            if data.isEmpty { h.readabilityHandler = nil; group.leave(); return }
            let events = parser.feed(data)
            guard !events.isEmpty else { return }
            DispatchQueue.main.async { for e in events { self?.received(e) } }
        }
        p.terminationHandler = { [weak self] child in
            let code = child.terminationStatus
            group.notify(queue: .main) { self?.finished(code: code) }
        }
        cancelRequested = false
        last = nil
        do { try p.run() } catch {
            out.fileHandleForReading.readabilityHandler = nil
            activeDirectory = nil
            return .failed("Не удалось запустить обработку: \(error.localizedDescription)")
        }
        process = p
        activeLabel = label
        return .started
    }

    private func received(_ e: ProgressEvent) {
        last = e
        onEvent?(e)
    }

    private func finished(code: Int32) {
        let outcome = Outcome(code: code, cancelled: cancelRequested, lastEvent: last, meaning: Self.meaning(code))
        process = nil
        activeDirectory = nil
        activeLabel = nil
        onExit?(outcome)
    }

    public static func meaning(_ code: Int32) -> Outcome.Meaning {
        switch code {
        case 0: return .succeeded
        case 69: return .modelMissing
        case 75: return .busy
        case 130: return .cancelled
        case 143: return .interrupted
        default: return .failed
        }
    }

    /// «Отменить»: SIGINT, как Ctrl-C в терминале. Процесс сам помечает этап `cancelled` и выходит.
    public func cancel() {
        guard let p = process, p.isRunning else { return }
        cancelRequested = true
        kill(p.processIdentifier, SIGINT)
    }

    /// Закрытие окна: приостановить работу (SIGTERM), состояние остаётся возобновляемым.
    public func suspendForExit() {
        guard let p = process, p.isRunning else { return }
        kill(p.processIdentifier, SIGTERM)
    }
}
