import AppKit

/// Где видно приложение. Основной процесс живёт только в строке меню. Окно, которое открыл человек
/// (Библиотека, настройки, первый запуск), — отдельный процесс: пока он жив, у CallRecorder есть значок
/// в Dock и в ⌘Tab. Процесс окна завершается при закрытии окна, и значок уходит вместе с ним.
/// Снимки и самопроверки остаются фоновыми, чтобы прогоны тестов не мигали в Dock.
public enum DockPresence {
    case menuBarOnly
    case window(automated: Bool)

    public var policy: NSApplication.ActivationPolicy {
        switch self {
        case .menuBarOnly: return .accessory
        case .window(let automated): return automated ? .accessory : .regular
        }
    }

    @MainActor public func apply(to app: NSApplication = .shared) {
        app.setActivationPolicy(policy)
    }
}
