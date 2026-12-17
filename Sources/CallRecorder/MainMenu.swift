import AppKit

/// Главное меню процесса окна. Без меню «Правка» Cmd+C/V/X/A/Z не доходят до полей ввода (accessory-приложение
/// само его не создаёт), а контекстное «Вставить» работает только с живым responder chain.
@MainActor
enum MainMenu {
    static func make() -> NSMenu {
        let main = NSMenu()
        main.addItem(submenuItem("Запись звонков", appMenu()))
        main.addItem(submenuItem("Правка", editMenu()))
        main.addItem(submenuItem("Окно", windowMenu()))
        return main
    }

    private static func submenuItem(_ title: String, _ menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        menu.title = title
        item.submenu = menu
        return item
    }

    private static func appMenu() -> NSMenu {
        let m = NSMenu()
        m.addItem(withTitle: "Скрыть", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        m.addItem(.separator())
        m.addItem(withTitle: "Закрыть окно", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        m.addItem(withTitle: "Выход", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        return m
    }

    /// Стандартные селекторы responder chain (target = nil → первый ответчик: поле или текстовый вид).
    static func editMenu() -> NSMenu {
        let m = NSMenu(title: "Правка")
        m.addItem(withTitle: "Отменить", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = m.addItem(withTitle: "Повторить", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        m.addItem(.separator())
        m.addItem(withTitle: "Вырезать", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        m.addItem(withTitle: "Копировать", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        m.addItem(withTitle: "Вставить", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        m.addItem(withTitle: "Выбрать всё", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        return m
    }

    private static func windowMenu() -> NSMenu {
        let m = NSMenu(title: "Окно")
        m.addItem(withTitle: "Свернуть", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        return m
    }
}
