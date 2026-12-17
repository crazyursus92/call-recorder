import Foundation
import APIKit

/// API поверх RecorderController: те же действия, что у кнопок, плюс проверка, что состояние действительно сменилось.
@MainActor
final class RecorderAPIControl: RecorderControl {
    private let controller: RecorderController
    private let autoRecord: () -> Bool
    private let previousFolder: () -> URL?
    private let appVersion: String
    /// Сколько следить за захватом после старта: он может упасть асинхронно.
    private let settle: TimeInterval
    /// Сколько ждать сохранения после остановки.
    private let saveWait: TimeInterval
    /// Хвост очереди команд: следующая начинается после конца предыдущей.
    private var tail: Task<Void, Never>?

    init(controller: RecorderController, autoRecord: @escaping () -> Bool = { AppSettings.autoRecord },
         previousFolder: @escaping () -> URL? = { AppSettings.previousRecordingsFolder() },
         appVersion: String = RecordingStore.appVersion, settle: TimeInterval = 1,
         saveWait: TimeInterval = 5) {
        self.controller = controller
        self.autoRecord = autoRecord
        self.previousFolder = previousFolder
        self.appVersion = appVersion
        self.settle = settle
        self.saveWait = saveWait
    }

    func status() async -> APIStatus { snapshot() }

    func recordingFolders() async -> [URL] {
        let current = controller.recordingsRoot
        guard let previous = previousFolder(),
              previous.standardizedFileURL.path != current.standardizedFileURL.path else { return [current] }
        return [current, previous]
    }

    func perform(_ command: APICommand) async -> APICommandResult {
        let previous = tail
        let task = Task { @MainActor in
            await previous?.value
            // Клиент отключился или API выключили, пока команда ждала очереди: не выполняем.
            if Task.isCancelled { return APICommandResult(outcome: .busy, changed: false, status: self.snapshot()) }
            return await self.execute(command)
        }
        tail = Task { _ = await task.value }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private func execute(_ command: APICommand) async -> APICommandResult {
        func result(_ outcome: APICommandResult.Outcome, changed: Bool = false) -> APICommandResult {
            APICommandResult(outcome: outcome, changed: changed, status: snapshot())
        }
        switch controller.phase {
        case .recovering, .saving:
            return result(.busy)
        case .idle:
            guard command == .start else { return result(.notRecording) }
            controller.startManually()
            return await survived() ? result(.started, changed: true) : result(.failed)
        case .recording:
            switch command {
            case .start:
                return result(.alreadyRecording)
            case .stop:
                let id = controller.session?.id
                controller.stopManually()
                guard controller.phase != .recording else { return result(.failed) }
                await wait(saveWait) { self.controller.phase == .saving }
                // Долгое сохранение: stopped, а в статусе видно saving.
                let saved = controller.phase == .saving || controller.lastSavedRecording?.id == id
                return saved ? result(.stopped, changed: true) : result(.failed, changed: true)
            case .split:
                let old = controller.session?.id
                controller.splitManually()
                guard controller.session?.id != old else { return result(.failed) }
                return await survived() ? result(.split, changed: true) : result(.failed)
            }
        }
    }

    /// Запись идёт и не сорвалась за `settle`. Штатный стоп в это окно (без ошибки) срывом не считается.
    private func survived() async -> Bool {
        await wait(settle) { self.controller.phase == .recording }
        return controller.phase == .recording || controller.displayError == nil
    }

    /// Ждать, пока условие верно, но не дольше `seconds`.
    private func wait(_ seconds: TimeInterval, while condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while condition(), !Task.isCancelled, Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func snapshot() -> APIStatus {
        let state: APIStatus.State
        switch controller.phase {
        case .recovering: state = .recovering
        case .idle: state = .idle
        case .recording: state = .recording
        case .saving: state = .saving
        }
        let current = controller.session.map {
            APIStatus.Current(id: $0.id, startedAt: PublicStatusFormat.iso($0.startedAt), manual: $0.manual,
                              sourceName: $0.appName, title: $0.windowTitle)
        }
        return APIStatus(state: state, autoRecord: autoRecord(), recording: current,
                         lastRecordingID: controller.lastSavedRecording?.id, error: errorText(), appVersion: appVersion)
    }

    /// Известные папки убираем целиком (в путях бывают пробелы), остальное чистит sanitize.
    private func errorText() -> String? {
        var text = controller.displayError
        for folder in [controller.recordingsRoot, controller.root] {
            text = text?.replacingOccurrences(of: folder.path, with: "…")
        }
        return PublicStatusFormat.sanitize(text)
    }
}
