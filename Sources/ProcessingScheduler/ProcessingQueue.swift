import Darwin
import Foundation
import os
import ProcessKit

/// Готовые каталоги и processing.json образуют очередь на диске.
public final class ProcessingQueue: @unchecked Sendable {
    private let work = DispatchQueue(label: "org.aozhiganov.callrecorder.processing-queue", qos: .utility)
    private let executable: URL
    private let root: URL
    private let models: ModelDisk
    private let automaticStart: Date
    private let log = Logger(subsystem: "org.aozhiganov.callrecorder", category: "processing")
    private var folders: Set<URL> = []
    private var pending: [URL: Date] = [:]
    private typealias Requirement = ProcessingCommand.ModelRequirement
    private struct ModelStamp: Equatable {
        let revision: String
        let date: Date
    }

    private var modelWait: [URL: ModelStamp] = [:]
    private var waitingFor: [URL: ModelID] = [:]
    private var modelWatches: [ModelID: DispatchSourceFileSystemObject] = [:]
    private var crashing: [URL: Int] = [:]
    private var current: (url: URL, process: Process, availableModels: [Requirement: ModelStamp])?
    private var allowed = false
    private var stopped = false
    private var wake: DispatchWorkItem?

    public init(executable: URL, root: URL, automaticStart: Date) {
        self.executable = executable; self.root = root; self.automaticStart = automaticStart
        models = ModelDisk(root: root)
    }

    public func update(folder: URL, previous: URL? = nil, allowed: Bool, rescan: Bool = false) {
        work.async { [self] in
            guard !stopped else { return }
            let selected = Set([folder, previous].compactMap { $0 })
            let scanFolders = rescan ? selected : selected.subtracting(folders)
            folders = selected
            for directory in scanFolders { scan(directory) }
            if rescan { for directory in Array(pending.keys) { pending[directory] = .distantPast } }
            self.allowed = allowed
            if !allowed, current?.process.isRunning == true { current?.process.terminate() }
            pump()
        }
    }

    /// `requested` — запись просит обработать пользователь (загруженный файл): берём независимо от даты начала.
    /// Просьба хранится в processing.json, поэтому переживает перезапуск приложения.
    public func enqueue(_ directory: URL, requested: Bool = false) {
        work.async { [self] in
            guard !stopped else { return }
            if requested {
                do { try ProcessingCommand.prepare(directory, model: models.selectedASR) }
                catch { log.error("Не удалось поставить запись в очередь обработки.") }
            }
            add(directory)
            pump()
        }
    }

    public func stop() {
        work.sync {
            stopped = true
            wake?.cancel()
            for source in modelWatches.values { source.cancel() }
            modelWatches.removeAll()
            if current?.process.isRunning == true { current?.process.terminate() }
        }
    }

    private func scan(_ folder: URL) {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        let candidates = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys,
                                                                      options: [.skipsHiddenFiles])) ?? []
        for url in candidates {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isDirectory == true,
                  values.isSymbolicLink != true else { continue }
            add(url)
        }
    }

    private func add(_ directory: URL) {
        let directory = directory.standardizedFileURL
        guard current?.url != directory, pending[directory] == nil,
              let input = try? RecordingInput(directory) else { return }
        do {
            if let state = try ProcessingCommand.readState(in: directory) {
                guard let next = ProcessingStage.executable.first(where: { state[$0].status != .succeeded }),
                      state[next].status != .failed, state[next].status != .cancelled else { return }
            } else {
                guard isNewAutomaticRecording(input) else { return }
                try ProcessingCommand.prepare(directory, model: models.selectedASR)
            }
            pending[directory] = .distantPast
        } catch { log.error("Не удалось прочитать состояние обработки записи.") }
    }

    private func pump() {
        wake?.cancel()
        wake = nil
        guard allowed, !stopped, current == nil else { return }
        defer { pruneModelWatches() }
        let now = Date()
        for (directory, date) in pending.sorted(by: { ($0.value, $0.key.path) < ($1.value, $1.key.path) }) where date <= now {
            do {
                guard (try? RecordingInput(directory)) != nil,
                      let state = try ProcessingCommand.readState(in: directory),
                      let next = ProcessingStage.executable.first(where: { state[$0].status != .succeeded }),
                      state[next].status != .failed, state[next].status != .cancelled else {
                    drop(directory)
                    continue
                }
                if let requirement = ProcessingCommand.requiredModel(for: next, state: state) {
                    let stamp = installedStamp(requirement)
                    if stamp == nil || modelWait[directory] == stamp {
                        waitingFor[directory] = requirement.id
                        watchModel(requirement.id)
                        continue
                    }
                }
                let process = Process()
                process.executableURL = executable
                process.arguments = ["--process", directory.path]
                var environment = ProcessInfo.processInfo.environment
                environment["CALLRECORDER_HOME"] = root.path
                process.environment = environment
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                process.terminationHandler = { [weak self] child in
                    self?.work.async { [weak self] in self?.finished(child, directory: directory) }
                }
                let requirements = Set(ProcessingStage.executable.drop(while: { $0 != next }).compactMap {
                    ProcessingCommand.requiredModel(for: $0, state: state)
                })
                let availableModels = requirements.reduce(into: [Requirement: ModelStamp]()) {
                    $0[$1] = installedStamp($1)
                }
                try process.run()
                drop(directory)
                current = (directory, process, availableModels)
                return
            } catch {
                drop(directory)
                log.error("Не удалось запустить обработку записи.")
            }
        }
        // Только повторы после занятой блокировки или сбоя имеют срок.
        // Отсутствие модели ждёт события каталога без таймера.
        if let next = pending.values.filter({ $0 > now }).min() {
            let item = DispatchWorkItem { [weak self] in self?.pump() }
            wake = item
            work.asyncAfter(deadline: .now() + max(0, next.timeIntervalSinceNow), execute: item)
        }
    }

    private func drop(_ directory: URL) {
        pending.removeValue(forKey: directory)
        modelWait.removeValue(forKey: directory)
        waitingFor.removeValue(forKey: directory)
    }

    private func pruneModelWatches() {
        let needed = Set(waitingFor.values)
        for id in Array(modelWatches.keys) where !needed.contains(id) {
            modelWatches.removeValue(forKey: id)?.cancel()
        }
    }

    private func isNewAutomaticRecording(_ input: RecordingInput) -> Bool {
        input.startedAt >= automaticStart &&
            FileManager.default.fileExists(atPath: input.directory.appendingPathComponent("meta.json").path)
    }

    private func watchModel(_ model: ModelID) {
        guard modelWatches[model] == nil else { return }
        let folder = models.parent(model)
        do {
            try models.prepareParent(model)
        } catch {
            log.error("Не удалось наблюдать за каталогом модели.")
            return
        }
        let fd = open(folder.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .revoke], queue: work)
        // Повторная сверка после регистрации закрывает окно между чтением и подпиской.
        source.setRegistrationHandler { [weak self] in self?.pump() }
        source.setEventHandler { [weak self] in self?.modelChanged(model) }
        source.setCancelHandler { close(fd) }
        modelWatches[model] = source
        source.resume()
    }

    private func modelChanged(_ model: ModelID) {
        guard let source = modelWatches[model] else { return }
        if !source.data.intersection([.rename, .delete, .revoke]).isEmpty {
            modelWatches.removeValue(forKey: model)?.cancel()
        }
        pump()
    }

    private func installedStamp(_ requirement: Requirement) -> ModelStamp? {
        guard let model = models.installed(requirement.id, revision: requirement.revision),
              let date = models.inventoryDate(model) else { return nil }
        return ModelStamp(revision: model.revision, date: date)
    }

    private func finished(_ child: Process, directory: URL) {
        guard let current, current.process === child else { return }
        let availableModels = current.availableModels
        self.current = nil
        defer { pump() }
        guard !stopped else { return }
        let status = child.terminationStatus
        if status == 69, let state = try? ProcessingCommand.readState(in: directory),
           let stage = ProcessingStage.executable.first(where: { state[$0].status == .blocked }),
           let requirement = ProcessingCommand.requiredModel(for: stage, state: state) {
            modelWait[directory] = availableModels[requirement] ?? availableModels.first {
                $0.key.id == requirement.id && $0.value.revision == requirement.revision
            }?.value
            pending[directory] = .distantPast
        } else if status == 75 || status == 143 || (child.terminationReason == .uncaughtSignal && status == SIGTERM) {
            pending[directory] = Date().addingTimeInterval(status == 75 ? 15 : 0)
        } else if child.terminationReason == .uncaughtSignal && status != SIGINT {
            crashing[directory, default: 0] += 1
            if crashing[directory, default: 0] <= 3 {
                pending[directory] = Date().addingTimeInterval(15 * Double(crashing[directory, default: 0]))
            }
        } else {
            crashing.removeValue(forKey: directory)
        }
    }
}
