import AnalysisKit
import Foundation
import LibraryKit
import os
import SettingsBridge

/// SwiftUI загружается только в процессы окон.
@_cdecl("callrecRunLibrary")
public func callrecRunLibrary(_ json: UnsafePointer<CChar>) -> Int32 {
    guard let arguments = try? JSONDecoder().decode([String].self, from: Data(String(cString: json).utf8)) else { return 2 }
    return MainActor.assumeIsolated { LibraryApp.run(arguments: arguments) }
}

@_cdecl("callrecRunSettings")
public func callrecRunSettings(_ json: UnsafePointer<CChar>, _ call: SettingsCall) -> Int32 {
    guard let arguments = try? JSONDecoder().decode([String].self, from: Data(String(cString: json).utf8)) else { return 2 }
    return MainActor.assumeIsolated { SettingsApplication.run(arguments: arguments, call: call) }
}


// ModelCatalog остаётся в LibraryRuntime, чтобы не линковать классы LibraryKit в основной бинарник.
@_cdecl("callrecSettingsModels")
public func callrecSettingsModels(_ json: UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>? {
    guard let request = try? JSONDecoder().decode(SettingsModelRequest.self, from: Data(String(cString: json).utf8))
    else { return nil }

    var result = SettingsModelCatalog()
    do {
        if let id = request.select { try ModelCatalog.select(ModelRef(id), root: request.root) }
        let models = ModelCatalog.load(root: request.root)
        var seen = Set<String>()
        let candidates = [models.selectedASR] + models.installed.map(\.ref) + models.available.map(\.ref)
        result.selected = models.selectedASR.id
        result.choices = candidates.filter { $0.engine == "whisperkit" && seen.insert($0.id).inserted }
            .map { SettingsModelChoice(id: $0.id, title: $0.title) }
    } catch {
        result.error = error.localizedDescription
    }
    guard let data = try? JSONEncoder().encode(result) else { return nil }
    return String(decoding: data, as: UTF8.self).withCString { strdup($0) }
}

/// Автоматический разбор одной записи (`CallRecorder --analyze`): аргументы — `[каталог, сервис]`.
/// Здесь, а не в основном бинарнике: классы AnalysisKit и LibraryKit живут только в LibraryRuntime.
@_cdecl("callrecRunAnalysis")
public func callrecRunAnalysis(_ json: UnsafePointer<CChar>) -> Int32 {
    guard let arguments = try? JSONDecoder().decode([String].self, from: Data(String(cString: json).utf8)),
          arguments.count == 2 else { return 2 }
    let directory = URL(fileURLWithPath: arguments[0], isDirectory: true)
    guard let meeting = MeetingLoader.load(directory, folder: .current) else { return 0 }
    let log = Logger(subsystem: "org.aozhiganov.callrecorder", category: "analysis")
    final class Box: @unchecked Sendable { var value: [AutoAnalysis.Outcome] = [] }
    let box = Box(), done = DispatchSemaphore(value: 0)
    let service = AutoAnalysis.service(arguments[1])
    Task.detached {
        box.value = await AutoAnalysis.run(meeting: meeting, service: service, runner: AnalysisRunner())
        done.signal()
    }
    done.wait()
    for outcome in box.value {
        if let error = outcome.error {
            log.error("auto analysis \(outcome.template, privacy: .public): \(error, privacy: .public)")
        } else {
            log.info("auto analysis \(outcome.template, privacy: .public): saved")
        }
    }
    return box.value.contains { $0.error != nil } ? 1 : 0
}
