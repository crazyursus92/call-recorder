import Foundation
import LibraryKit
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
