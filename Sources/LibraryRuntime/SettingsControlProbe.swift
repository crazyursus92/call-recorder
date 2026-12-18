import AppKit
import SettingsBridge

/// Прогон работает только с настройками и системными службами, подменёнными в процессе снимка.
@MainActor
final class SettingsControlProbe: NSObject {
    private let app: SettingsApplication
    private let driver: PressDriver
    private var failures: [String] = []

    private init(app: SettingsApplication, window: NSWindow) {
        self.app = app
        driver = PressDriver(window: window)
    }

    static func run(in app: SettingsApplication, snapshot: URL) async {
        guard let window = app.window else { exit(1) }
        let probe = SettingsControlProbe(app: app, window: window)
        await probe.run()
        app.capture(snapshot)
        let result = probe.failures.isEmpty ? "Проверка настроек пройдена.\n"
            : probe.failures.joined(separator: "\n") + "\n"
        FileHandle.standardOutput.write(Data(result.utf8))
        if !probe.failures.isEmpty {
            FileHandle.standardError.write(Data(probe.driver.dump().utf8))
            exit(1)
        }
        // Последним событием проверяем закрытие окна сразу после ввода.
        await probe.select(.speakers)
        guard let field = probe.element("ownNames") else { exit(1) }
        probe.focus(field)
        await probe.wait()
        probe.selectAll()
        probe.driver.type("Final")
        app.probeClosing = true
        probe.driver.key(13, "w", .command)
        await probe.wait()
        FileHandle.standardError.write(Data("⌘W не закрыл окно.\n".utf8))
        exit(1)
    }

    private func run() async {
        driver.activateAccessibility()
        await wait()

        for pane in SettingsPane.allCases { await select(pane) }

        driver.key(3, "f", .command)
        await wait()
        driver.type("бакет")
        await wait()
        expect(app.model.query == "бакет", "Ввод в поиск по ⌘F")
        expect(app.model.pane == .s3, "Поиск открывает подходящий раздел")
        await press("settings.clearSearch")

        let groups: [(SettingsPane, [SettingsToggle])] = [
            (.recording, [.split, .badge, .launch]),
            (.autorecord, [.autoRecord]),
            (.speakers, [.speakers, .speakerDebug]),
            (.processing, [.acOnly, .avoidRecording]),
            (.s3, [.upload]),
            (.control, [.api, .urlCommands, .publicStatus]),
            (.updates, [.updateAuto]),
        ]
        for (pane, toggles) in groups {
            await select(pane)
            for option in toggles {
                let previous = app.model.state.toggles[option]
                await press("toggle.\(option.rawValue)")
                expect(app.model.state.toggles[option] != previous, option.rawValue)
            }
        }

        await select(.autorecord)
        for id in ["ru.yandex.desktop.telemost", "us.zoom.xos"] {
            let previous = app.model.state.apps.first(where: { $0.id == id })?.isEnabled
            await press("app.\(id)")
            expect(previous != nil && app.model.state.apps.first(where: { $0.id == id })?.isEnabled != previous, "Приложение \(id)")
        }
        await press("addApp")
        expect(app.model.state.apps.contains(where: { $0.id == "com.example.calls" }), "Добавление приложения")
        await press("remove.com.example.calls")
        expect(!app.model.state.apps.contains(where: { $0.id == "com.example.calls" }), "Удаление приложения")
        await adjust("startDelay")
        await adjust("stopDelay")
        expect(app.model.state.startDelay == 5 && app.model.state.stopDelay == 50, "Ползунки задержек")
        await type("exclusions", "com.example.new")
        expect(app.model.state.exclusions == "com.example.new", "Исключения")

        await select(.speakers)
        await press("request.screen")
        expect(app.model.state.screenRestartHint, "Подсказка о перезапуске")
        await type("ownNames", "Mira")
        expect(app.model.state.ownNames == "Mira", "Имя в звонках")

        await select(.processing)
        await chooseModel(app.model.state.models.first(where: { $0.id == "large-v3" })?.title ?? "large-v3")
        expect(app.model.state.selectedModel == "large-v3", "Выбор модели")
        await press("openModels")

        await select(.storage)
        await press("migrate")
        expect(app.model.state.folderNotice?.text.contains("Перенесено") == true, "Ответ на перенос")
        await press("chooseFolder")
        expect(app.model.state.folder.hasSuffix("Новая папка записей"), "Выбор папки")
        await press("defaultFolder")
        expect(!app.model.state.hasCustomFolder, "Папка по умолчанию")
        await adjust("retentionDays")
        expect(app.model.state.retentionDays == 8, "Срок хранения: \(app.model.state.retentionDays)")

        await select(.s3)
        await type("s3.endpoint", "https://s3.test.invalid")
        await type("s3.region", "eu-west-1")
        await type("s3.bucket", "test-bucket")
        await type("s3.prefix", "archive")
        await type("s3.accessKey", "TEST-ACCESS-KEY")
        await press("s3.pathStyle")
        await pasteSecret()
        await press("saveS3")
        let fields = app.model.state.s3
        expect(fields.endpoint == "https://s3.test.invalid" && fields.region == "eu-west-1"
               && fields.bucket == "test-bucket" && fields.prefix == "archive"
               && fields.accessKey == "TEST-ACCESS-KEY" && !fields.pathStyle && app.model.secret.isEmpty,
               "Сохранение полей S3: \(fields)")
        await press("testS3")
        expect(app.model.state.s3Notice?.text == "Подключение работает", "Ответ на проверку S3")

        await select(.control)
        await press("copyToken")
        expect(app.model.state.apiNotice?.text == "Токен скопирован.", "Копирование токена")
        await select(.s3)
        await press("copyBackupKey")
        expect(app.model.state.backupNotice?.text.hasPrefix("Ключ скопирован") == true, "Копирование ключа копии")
        await press("restoreVoices")
        expect(app.model.state.backupNotice?.text == "Восстановлено людей: 2.", "Восстановление голосов")
        await select(.permissions)
        for permission in [SettingsPermission.microphone, .systemAudio, .accessibility] {
            await press("open.\(permission.rawValue)")
            if app.model.state.permissions[permission]?.canRequest == true { await press("request.\(permission.rawValue)") }
        }
        await press("refreshPermissions")
        expect(SettingsPermission.allCases.allSatisfy { app.model.state.permissions[$0] == .granted },
               "Запрос и обновление разрешений")
        await select(.updates)
        await press("checkUpdates")
        await press("installUpdate")
        expect(!app.model.state.update.canInstall, "Установка обновления")
    }

    private func select(_ pane: SettingsPane) async {
        guard let row = element("pane.\(pane.rawValue)") else { return }
        if app.model.pane != pane {
            if !row.press() { driver.click(row.frame.center) }
            await wait()
        }
        expect(app.model.pane == pane, "Раздел \(pane.rawValue)")
    }

    private func element(_ id: String) -> PressDriver.Element? {
        driver.wake()
        let selector = NSSelectorFromString("accessibilityIdentifier")
        let matches = driver.elements().filter { element in
            element.object.responds(to: selector)
                && element.object.perform(selector)?.takeUnretainedValue() as? String == id
        }
        let result = matches.first(where: { !$0.frame.isEmpty && !$0.role.isEmpty }) ?? matches.first
        if result == nil { failures.append("Элемент \(id) отсутствует в дереве доступности") }
        return result
    }

    private func press(_ id: String) async {
        guard let element = element(id) else { return }
        // NSSwitch переключается, но отвечает false: повторный щелчок вернул бы прежнее значение.
        let pressed = element.press() || element.object is NSSwitch
        if !pressed { driver.click(element.frame.center) }
        await wait()
    }

    private func adjust(_ id: String) async {
        guard let element = element(id) else { return }
        let control = id == "retentionDays" ? driver.elements().first {
            $0.role == "AXIncrementor" && element.frame.intersects($0.frame)
        } ?? element : element
        let days = app.model.state.retentionDays
        let didIncrement = control.increment()
        await wait()
        if !didIncrement && (id != "retentionDays" || app.model.state.retentionDays == days) {
            driver.click(NSPoint(x: control.frame.midX, y: control.frame.maxY - 4))
            if id != "retentionDays" { driver.key(124, "\u{F703}") }
            await wait()
        }
    }

    private func type(_ id: String, _ text: String) async {
        guard let element = element(id) else { return }
        focus(element)
        await wait()
        selectAll()
        driver.type(text)
        await wait()
    }

    private func chooseModel(_ name: String) async {
        if NSScreen.main == nil {
            driver.wake()
            guard let option = driver.elements().first(where: { $0.role == "AXRadioButton" && $0.label == name }) else {
                failures.append("Модель \(name) отсутствует в списке")
                return
            }
            option.press()
            await wait()
            return
        }
        guard let picker = element("selectedModel") else { return }
        let tracker = CapturedMenu()
        let observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification,
                                                               object: nil, queue: nil) { note in
            MainActor.assumeIsolated {
                guard let menu = note.object as? NSMenu else { return }
                tracker.menu = menu
                RunLoop.main.perform(inModes: [.eventTracking, .default]) { menu.cancelTrackingWithoutAnimation() }
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        if !picker.press() { driver.click(picker.frame.center) }
        await wait()
        guard let menu = tracker.menu else { failures.append("Меню выбора модели не открылось"); return }
        menu.update()
        guard let item = menu.items.first(where: { $0.title == name }), let action = item.action else {
            failures.append("Модель \(name) отсутствует в меню")
            return
        }
        NSApp.sendAction(action, to: item.target, from: item)
        await wait()
    }

    @MainActor private final class CapturedMenu { var menu: NSMenu? }

    private func pasteSecret() async {
        guard let field = element("s3.secret") else { return }
        focus(field)
        await wait()
        app.probeClipboard = { "fixture-pasted" }
        defer { app.probeClipboard = nil }
        driver.key(9, "v", .command)
        await wait()
        expect(app.model.secret == "fixture-pasted", "⌘V в поле Secret Key")
    }

    private func focus(_ element: PressDriver.Element) {
        if let field = (element.object as? NSTextField) ?? (element.object as? NSCell)?.controlView as? NSTextField {
            field.selectText(nil)
            return
        }
        if let text = element.object as? NSTextView, driver.window.makeFirstResponder(text) { return }
        let center = element.frame.center
        let target = driver.elements().first { candidate in
            (candidate.object is NSTextField || candidate.object is NSTextView) && candidate.frame.contains(center)
        }?.object as? NSResponder
        if let target, driver.window.makeFirstResponder(target) { return }
        driver.click(center)
    }

    private func selectAll() {
        driver.key(0, "a", .command)
        if let editor = driver.window.firstResponder as? NSTextView, editor.selectedRange().length != editor.string.utf16.count {
            editor.selectAll(nil)
        }
    }

    private func wait() async { try? await Task.sleep(nanoseconds: 120_000_000) }

    private func expect(_ flag: @autoclosure () -> Bool, _ detail: String) {
        if !flag() { failures.append("Не прошла проверка: \(detail)") }
    }
}

private extension NSRect {
    var center: NSPoint { NSPoint(x: midX, y: midY) }
}
