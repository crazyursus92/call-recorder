import AppKit
import LibraryKit
import LLMKit

/// Проверка нажатий окна библиотеки: настоящие события и действия дерева доступности, результат — по состоянию модели и по журналам заглушек.
/// Запускается только вместе с `--snapshot`, `--runner` и на тестовой папке с меткой `.press-test-data` (`.agents-work/press.sh`).
@MainActor
final class PressRun {
    private let model: LibraryModel
    private let driver: PressDriver
    private let report: URL
    private let home: URL
    private var lines: [String] = []
    private var failures = 0
    private var passed = 0

    // Подставные выходы в систему: что окно попросило открыть, сохранить и показать.
    private var audioRequests = 0
    private var audioToImport: [URL] = []
    private var revealed: [URL] = []
    private let board = NSPasteboard(name: NSPasteboard.Name("org.aozhiganov.callrecorder.presstest"))
    private var exportURL: URL { home.appendingPathComponent("export.md") }

    init?(model: LibraryModel, window: NSWindow, report: URL) {
        let env = ProcessInfo.processInfo.environment
        guard let raw = env["CALLRECORDER_HOME"], !raw.isEmpty, env["CALLRECORDER_VOICES_EXECUTABLE"] != nil else { return nil }
        let home = URL(fileURLWithPath: raw)
        let fm = FileManager.default
        guard fm.fileExists(atPath: home.appendingPathComponent(".press-test-data").path),
              ["claude-stub", "codex-stub"].allSatisfy({ fm.isExecutableFile(atPath: home.appendingPathComponent($0).path) }) else { return nil }
        self.model = model
        self.home = home
        self.report = report
        driver = PressDriver(window: window)
        // Настоящие claude и codex не запускаются: пути подменены только на время этого процесса.
        var arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        arguments["claudePath"] = home.appendingPathComponent("claude-stub").path
        arguments["codexPath"] = home.appendingPathComponent("codex-stub").path
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        SystemActions.current.pasteboard = { [board] in board }
        SystemActions.current.audioFiles = { [weak self] in
            self?.audioRequests += 1
            defer { self?.audioToImport = [] }
            return self?.audioToImport ?? []
        }
        SystemActions.current.saveMarkdown = { [exportURL] _ in exportURL }
        SystemActions.current.reveal = { [weak self] in self?.revealed.append($0) }
    }

    // MARK: Отчёт

    private func section(_ title: String) { write("\n## \(title)") }

    private func check(_ name: String, _ ok: Bool, _ detail: String = "") {
        if ok { passed += 1 } else { failures += 1 }
        write("\(ok ? "OK  " : "FAIL") \(name)\(ok || detail.isEmpty ? "" : " — \(detail)")")
    }

    private func write(_ line: String) {
        lines.append(line)
        try? lines.joined(separator: "\n").write(to: report, atomically: true, encoding: .utf8)
    }

    // MARK: Ожидание и поиск

    private func pause(_ ms: UInt64 = 400) async { try? await Task.sleep(nanoseconds: ms * 1_000_000) }

    @discardableResult private func until(_ seconds: Double = 5, _ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > end { return false }
            await pause(100)
        }
        return true
    }

    /// Подпись поля SwiftUI бывает составной («Имя, Имя человека»): поля ищем по вхождению.
    private func find(_ label: String, role: String? = nil, prefix: Bool = false) -> PressDriver.Element? {
        driver.elements().first {
            (role == nil || $0.role == role)
                && (role == "AXTextField" ? $0.text.contains(label) : prefix ? $0.text.hasPrefix(label) : $0.text == label)
        }
    }

    private func waitFor(_ label: String, role: String? = nil, prefix: Bool = false) async -> PressDriver.Element? {
        for attempt in 0..<30 {
            if attempt % 5 == 0 { driver.wake() }
            if let e = find(label, role: role, prefix: prefix) { return e }
            await pause(100)
        }
        return nil
    }

    /// Нажатие действием доступности (`accessibilityPerformPress`).
    @discardableResult private func press(_ label: String, role: String? = "AXButton", prefix: Bool = false) async -> Bool {
        guard let e = await waitFor(label, role: role, prefix: prefix) else {
            check("найти «\(label)»", false, "нет в дереве доступности")
            return false
        }
        e.press()
        await pause()
        return true
    }

    /// Щелчок мышью по центру элемента: для жестов, которых действие доступности не вызывает.
    @discardableResult private func tap(_ label: String, role: String? = nil, prefix: Bool = false, x: CGFloat = 0.5) async -> Bool {
        guard let e = await waitFor(label, role: role, prefix: prefix) else {
            check("найти «\(label)»", false, "нет в дереве доступности")
            return false
        }
        let f = e.frame
        driver.click(NSPoint(x: f.minX + f.width * x, y: f.midY))
        await pause()
        return true
    }

    // MARK: Меню

    private final class Opened { var menu: NSMenu? }

    /// Открывает меню нажатием и выбирает пункт (для подменю — несколько названий). `false`, если пункта нет или он выключен.
    private func choose(_ path: [String], open: () -> Void) async -> Bool {
        let opened = Opened()
        let observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
            guard opened.menu == nil, let menu = note.object as? NSMenu else { return }
            opened.menu = menu
            RunLoop.main.perform(inModes: [.eventTracking, .default]) { menu.cancelTrackingWithoutAnimation() }
        }
        open()
        await until(3) { opened.menu != nil }
        NotificationCenter.default.removeObserver(observer)
        await pause(300)
        guard var menu = opened.menu else { return false }
        for (i, title) in path.enumerated() {
            menu.delegate?.menuNeedsUpdate?(menu)
            menu.update()
            guard let index = menu.items.firstIndex(where: { $0.title == title }) else {
                write("     в меню: \(menu.items.map(\.title))")
                return false
            }
            if i == path.count - 1 {
                guard menu.items[index].isEnabled else { return false }
                menu.performActionForItem(at: index)
            } else if let sub = menu.items[index].submenu { menu = sub }
            else { return false }
        }
        await pause()
        return true
    }

    private func chooseFromMenu(_ opener: String, _ path: [String], role: String? = nil) async -> Bool {
        guard let e = await waitFor(opener, role: role) else {
            write("     нет кнопки меню «\(opener)»")
            return false
        }
        let frame = e.frame
        return await choose(path) { driver.click(NSPoint(x: frame.midX, y: frame.midY)) }
    }

    private func key(_ code: UInt16, _ characters: String, _ modifiers: NSEvent.ModifierFlags = []) async {
        driver.key(code, characters, modifiers)
        await pause()
    }

    private func escape() async { await key(53, "\u{1b}") }

    // MARK: Данные

    private func id(_ tag: String) -> String { model.meetings.first { $0.id.hasSuffix("-" + tag) }?.id ?? "" }

    private func log(_ name: String) -> [String] {
        (try? String(contentsOf: home.appendingPathComponent(name), encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
    }

    private func open(_ tag: String) async {
        model.section = .meetings
        model.selection = id(tag)
        await until { model.detail?.id == id(tag) && model.detail?.isReady == true }
        await pause(600)
        driver.wake()
    }

    private func setSlow(_ on: Bool) {
        let url = home.appendingPathComponent("slow")
        if on { FileManager.default.createFile(atPath: url.path, contents: nil) } else { try? FileManager.default.removeItem(at: url) }
    }

    // MARK: Прогон

    func run() async -> Int {
        await until(10) { !model.isLoading && model.detail?.isReady == true }
        await pause(1500)
        driver.activateAccessibility()
        Self.actAsKeyWindow()
        await pause(1500)

        await player()
        await search()
        await filters()
        await importing()
        await toolbarActions()
        await meetingTabs()
        await rename()
        await transcript()
        await whoIs()
        await processing()
        await analysis()
        await people()
        await models()

        write("\nИтого: выполнено \(passed), не прошло \(failures)")
        UserDefaults.standard.removeObject(forKey: "analysisService")
        board.releaseGlobally()
        setSlow(false)
        return failures
    }

    /// Фоновому процессу система фокус не отдаёт, а щелчки по жестам SwiftUI без него пропадают.
    private static func actAsKeyWindow() {
        let yes: @convention(block) (AnyObject) -> Bool = { _ in true }
        for name in ["isKeyWindow", "isMainWindow"] {
            guard let method = class_getInstanceMethod(NSWindow.self, NSSelectorFromString(name)) else { continue }
            method_setImplementation(method, imp_implementationWithBlock(yes))
        }
        if let method = class_getInstanceMethod(NSApplication.self, NSSelectorFromString("isActive")) {
            method_setImplementation(method, imp_implementationWithBlock(yes))
        }
        NSApp.activate()
    }

    private func player() async {
        section("Плеер")
        await open("plan")
        guard let d = model.detail else { check("открыта встреча", false); return }
        d.micVolume = 0.02; d.systemVolume = 0.02   // тестовый тон не должен мешать
        await key(49, " ")
        check("пробел: пуск", await until { d.playback.isPlaying })
        await key(49, " ")
        check("пробел: пауза", await until { !d.playback.isPlaying })
        d.seek(to: 100); await pause()
        await key(124, String(UnicodeScalar(NSRightArrowFunctionKey)!))
        check("стрелка →: +5 с", abs(d.playback.time - 105) < 1, "время \(d.playback.time)")
        await key(123, String(UnicodeScalar(NSLeftArrowFunctionKey)!))
        check("стрелка ←: −5 с", abs(d.playback.time - 100) < 1, "время \(d.playback.time)")
        await key(124, String(UnicodeScalar(NSRightArrowFunctionKey)!), .option)
        check("⌥→: +30 с", abs(d.playback.time - 130) < 1, "время \(d.playback.time)")
        await press("Воспроизвести")
        check("кнопка «Воспроизвести»", await until { d.playback.isPlaying })
        await press("Пауза")
        check("кнопка «Пауза»", await until { !d.playback.isPlaying })
        d.seek(to: 100); await pause()
        await press("Вперёд на 10 секунд")
        check("кнопка «+10 с»", abs(d.playback.time - 110) < 1, "время \(d.playback.time)")
        await press("Назад на 10 секунд")
        check("кнопка «−10 с»", abs(d.playback.time - 100) < 1, "время \(d.playback.time)")
        await tap("Положение в записи", x: 0.5)
        check("шкала: щелчок в середину", await until { abs(d.playback.time - d.playback.duration / 2) < d.playback.duration * 0.1 }, "время \(d.playback.time)")
        await tap("Лента говорящих", x: 0.25)
        check("лента говорящих: щелчок на четверти", await until { abs(d.playback.time - d.playback.duration / 4) < d.playback.duration * 0.05 }, "время \(d.playback.time)")
        let rate = await chooseFromMenu("1×", ["1,5×"], role: "AXMenuButton")
        check("меню скорости: 1,5×", rate && d.rate == 1.5, "скорость \(d.rate)")
        await press("Громкость дорожек")
        if await waitFor("Громкость: Вы", role: "AXSlider") != nil {
            check("поповер громкости открыт", true)
            await tap("Громкость: Вы", role: "AXSlider", x: 0.8)
            await tap("Громкость: Собеседники", role: "AXSlider", x: 0.3)
            check("громкость «Вы»", abs(d.micVolume - 0.8) < 0.15, "\(d.micVolume)")
            check("громкость «Собеседники»", abs(d.systemVolume - 0.3) < 0.15, "\(d.systemVolume)")
            await escape()
            check("Esc закрывает поповер", await until { find("Громкость: Вы", role: "AXSlider") == nil })
        } else { check("поповер громкости открыт", false) }
        d.micVolume = 0.02; d.systemVolume = 0.02
    }

    private func search() async {
        section("Поиск")
        await open("plan")
        await key(3, "f", .command)
        let field = driver.window.firstResponder as? NSText
        check("⌘F ставит курсор в поиск", field != nil, "\(String(describing: driver.window.firstResponder))")
        driver.type("ретро")
        check("ввод в поиск фильтрует список", await until { model.query == "ретро" && model.visible.count == 1 }, "«\(model.query)», \(model.visible.count)")
        await key(49, " ")
        check("пробел в поиске с текстом печатается, а не играет", model.detail?.playback.isPlaying != true && model.query == "ретро ", "«\(model.query)»")
        await escape()
        check("Esc очищает поиск", await until { model.query.isEmpty && model.visible.count == model.meetings.count }, "«\(model.query)»")
        driver.window.makeFirstResponder(nil)
        await key(3, "f", .command)
        driver.type("возвраты")
        check("поиск по тексту расшифровки", await until { !model.visible.isEmpty && model.visible.count < model.meetings.count }, "\(model.visible.count)")
        driver.type(" ничегошеньки")
        check("«Ничего не найдено»", await waitFor("Ничего не найдено", prefix: true) != nil && model.visible.isEmpty)
        await escape()
        driver.window.makeFirstResponder(nil)
    }

    /// Меню кнопки тулбара: то же меню, которое AppKit показывает для этой кнопки; пункт выполняется через его action.
    private func toolbarMenu(_ label: String, _ path: [String]) async -> Bool {
        guard var menu = driver.window.toolbar?.items.first(where: { $0.label == label })?.menuFormRepresentation?.submenu else {
            write("     в тулбаре нет меню «\(label)»")
            return false
        }
        for (i, title) in path.enumerated() {
            menu.delegate?.menuNeedsUpdate?(menu)
            menu.update()
            guard let index = menu.items.firstIndex(where: { $0.title == title }) else {
                write("     в меню «\(label)»: \(menu.items.map(\.title))")
                return false
            }
            if i == path.count - 1 {
                guard menu.items[index].isEnabled else { write("     пункт «\(title)» выключен"); return false }
                menu.performActionForItem(at: index)
            } else if let sub = menu.items[index].submenu { menu = sub }
            else { return false }
        }
        await pause()
        return true
    }

    private func filters() async {
        section("Фильтры")
        await open("plan")
        let total = model.meetings.count
        func filter(_ path: [String]) async -> Bool { await toolbarMenu("Фильтр", path) }
        var ok = await filter(["Google Meet"])
        check("фильтр по приложению", ok && model.appFilter != nil && model.visible.count < total, "\(model.visible.count) из \(total)")
        ok = await filter(["Все приложения"])
        check("«Все приложения»", ok && model.appFilter == nil && model.visible.count == total)
        ok = await filter(["Олег Нестеров"])
        check("фильтр по участнику", ok && model.personFilter == "p-oleg" && model.visible.count == 2, "\(model.visible.count)")
        ok = await filter(["Все люди"])
        check("«Все люди»", ok && model.personFilter == nil && model.visible.count == total)
    }

    private func audioFile(_ name: String) -> URL {
        let url = home.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.copyItem(at: home.appendingPathComponent("recordings/\(id("vmem"))/mic.m4a"), to: url)
        return url
    }

    private func importing() async {
        section("Импорт")
        var count = model.meetings.count
        audioToImport = [audioFile("Диктофон.m4a")]
        await key(31, "o", .command)
        check("⌘O открывает выбор файла", audioRequests == 1)
        check("выбранный файл появился в списке", await until(20) { model.meetings.count == count + 1 }, "\(model.meetings.count)")
        await until(10) { !model.jobs.isBusy }
        check("загруженная запись ушла в обработку", log("runner.log").contains { $0.hasPrefix("--process") })
        await press("Загрузить аудиофайл")
        check("кнопка «Загрузить аудиофайл» открывает выбор файла", audioRequests == 2)
        count = model.meetings.count
        let dropped = await drop(audioFile("Перетащили.m4a"))
        check("перетаскивание файла в список", await until(20) { dropped && model.meetings.count == count + 1 }, "принято: \(dropped)")
        await until(10) { !model.jobs.isBusy && model.importer.running == nil }
        model.importer.add([home.appendingPathComponent("нет такого.m4a")], to: model)
        check("ошибка загрузки показана", await until(10) { model.importer.problem != nil })
        await press("Скрыть сообщение")
        check("«Скрыть сообщение» убирает ошибку загрузки", model.importer.problem == nil)
    }

    /// Бросок файла на область списка: тот же протокол, которым AppKit отдаёт перетаскивание виду.
    private func drop(_ file: URL) async -> Bool {
        let board = NSPasteboard(name: NSPasteboard.Name("org.aozhiganov.callrecorder.presstest.drag"))
        board.clearContents()
        board.writeObjects([file as NSURL])
        defer { board.releaseGlobally() }
        let views = driver.elements().compactMap { $0.object as? NSView }.filter { !$0.registeredDraggedTypes.isEmpty }
        for view in views where String(describing: Swift.type(of: view)).contains("DraggingDestination") {
            let center = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
            let info = PressDrag(pasteboard: board, window: driver.window, location: center)
            guard view.draggingEntered(info) != [], view.prepareForDragOperation(info) else { continue }
            if view.performDragOperation(info) { return true }
        }
        return false
    }

    private func toolbarActions() async {
        section("Меню «…» встречи и части")
        await open("plan")
        func more(_ title: String) async -> Bool { await toolbarMenu("Ещё", [title]) }
        board.clearContents()
        var ok = await more("Скопировать расшифровку")
        check("«…» → копирование", ok && board.string(forType: .string)?.contains("Давайте начнём") == true)
        check("сообщение «скопирована»", await waitFor("Расшифровка скопирована.") != nil)
        await press("Скрыть сообщение")
        check("«Скрыть сообщение» убирает уведомление", model.jobs.notice == nil)
        ok = await more("Экспорт в Markdown…")
        check("«…» → экспорт в Markdown", ok && (try? String(contentsOf: exportURL, encoding: .utf8))?.contains("Давайте начнём") == true)
        ok = await more("Показать в Finder")
        check("«…» → показать в Finder", ok && revealed.last?.lastPathComponent == id("plan"))
        await open("week")
        await press("Часть 2 из 2")
        check("части разделённой встречи: переход ко второй", await until { model.selection == id("sync") })
        await open("sync")
        await press("Часть 1 из 2")
        check("части разделённой встречи: переход к первой", await until { model.selection == id("week") })
    }

    /// Реплики видны только на вкладке «Диалог»: встреча с резюме открывается на нём.
    private func showDialog() async {
        await press("Диалог", role: "AXRadioButton")
        await pause()
        driver.wake()
    }

    private func meetingTabs() async {
        section("Вкладки встречи")
        await open("plan")
        check("встреча с резюме открывается на «Резюме»", await waitFor("Главное", prefix: true) != nil)
        await press("Задачи", role: "AXRadioButton")
        check("«Задачи» из разбора «Решения и задачи»", await waitFor("•  Тимур Садыков: выкатить оплату", prefix: true) != nil)
        await press("Договорённости", role: "AXRadioButton")
        check("«Договорённости»", await waitFor("•  Оплата идёт первой", prefix: true) != nil)
        await press("Диалог", role: "AXRadioButton")
        check("«Диалог» показывает реплики", await waitFor("Я, 0:16", prefix: true) != nil)
        await open("retr")
        check("встреча без резюме открывается на диалоге", await waitFor("Резюме пока нет", prefix: true) == nil)
        await press("Резюме", role: "AXRadioButton")
        check("пустое «Резюме» предлагает разобрать", await waitFor("Резюме пока нет", prefix: true) != nil)
    }

    private func rename() async {
        section("Название встречи")
        await open("plan")
        guard let d = model.detail else { return }
        let original = d.summary.title
        let file = d.summary.directory.appendingPathComponent(MeetingTitle.fileName)
        func edit(_ text: String?) async {
            await press("Переименовать встречу")
            await pause()
            if let text {
                await key(0, "a", .command)
                driver.type(text)
            }
        }
        await edit("Планёрка: новое имя")
        check("карандаш открывает правку названия", driver.window.firstResponder is NSText)
        await key(36, "\r")
        check("Return сохраняет название", await until { model.detail?.summary.title == "Планёрка: новое имя" },
              model.detail?.summary.title ?? "")
        check("название записано в title.json", MeetingTitle.read(d.summary.directory) == "Планёрка: новое имя")
        check("список показывает новое название",
              model.meetings.first { $0.id == id("plan") }?.title == "Планёрка: новое имя")
        await edit("Не то")
        await escape()
        await pause()
        check("Esc отменяет правку", model.detail?.summary.title == "Планёрка: новое имя" && driver.window.firstResponder as? NSText == nil)
        await edit("")
        await key(0, "a", .command)
        await key(51, "\u{7f}")
        await key(36, "\r")
        check("пустое название возвращает прежнее", await until { model.detail?.summary.title == original }
              && !FileManager.default.fileExists(atPath: file.path), model.detail?.summary.title ?? "")
        driver.window.makeFirstResponder(nil)
    }

    private func transcript() async {
        section("Расшифровка: переход по времени")
        await open("plan")
        await showDialog()
        guard let d = model.detail else { return }
        d.seek(to: 0); await pause()
        await tap("Я, 0:16", prefix: true, x: 0.6)
        check("щелчок по реплике перематывает", await until { abs(d.playback.time - 16) < 2 }, "время \(d.playback.time)")
        await press("Я, 1:17", prefix: true)
        check("нажатие реплики через доступность перематывает", await until { abs(d.playback.time - 77) < 2 }, "время \(d.playback.time)")
        if let e = find("Расшифровка") {
            driver.scroll(at: NSPoint(x: e.frame.midX, y: e.frame.midY), lines: -5)
            await pause()
        }
        check("прокрутка отключает слежение", !d.cursor.follow)
        d.seek(to: 80, resumeFollow: false)      // до первой реплики кнопки нет: возвращать некуда
        if await waitFor("К текущей реплике", role: "AXButton") != nil {
            await press("К текущей реплике")
            check("«К текущей реплике» возвращает слежение", d.cursor.follow)
        } else {
            check("кнопка «К текущей реплике» видна", false)
        }
    }

    private func whoIs() async {
        section("«Кто это?»")
        await open("plan")
        await showDialog()
        func voices() -> [String] { log("voices.log") }
        await tap("Марина Ковалёва", role: "AXButton")
        check("имя в легенде открывает «Кто это?»", model.modal != nil)
        await escape()
        check("Esc закрывает карточку", await until { model.modal == nil })
        model.detail?.seek(to: 0); await pause(900)
        if let e = await waitFor("Марина Ковалёва, 0:04", prefix: true) {
            driver.click(NSPoint(x: e.frame.minX + 28, y: e.frame.maxY - 28)); await pause(700)
            check("кружок у реплики открывает «Кто это?»", model.modal != nil)
        }
        await press("Послушать фрагмент речи этого говорящего")
        check("«Послушать»", await until { model.fragments.currentKey != nil })
        await press("Остановить фрагмент")
        check("«Стоп»", await until { model.fragments.currentKey == nil })
        await press("Тимур Садыков,", prefix: true)
        check("выбор человека из списка", await until { voices().contains { $0.contains("\"assign\"") && $0.contains("p-timur") } })
        await press("Не сейчас")
        check("«Не сейчас»", await until { model.modal == nil })
        await press("Марина Ковалёва")
        await press("Снять имя")
        check("«Снять имя»", await until { voices().contains { $0.contains("\"clear\"") } })
        await press("Пересчитать")
        check("«Пересчитать» после назначения", await until { if case .refresh? = model.modal { return true }; return false })
        await press("Пересчитать")
        check("пересчёт других встреч", await until(10) { voices().contains { $0.contains("\"refresh\"") } })
        await press("Готово")
        check("«Готово» закрывает пересчёт", await until { model.modal == nil })
        await open("plan")
        await press("Илья Орлов")
        driver.wake()
        await tap("Имя человека", role: "AXTextField")
        driver.type("Новый Гость")
        await pause()
        await press("Новый человек «Новый Гость»", prefix: true)
        check("создание нового человека", await until { voices().contains { $0.contains("Новый Гость") } })
        await press("Не сейчас")
        await press("Тимур Садыков")
        await tap("Имя человека", role: "AXTextField")
        driver.type("Марина К.")
        await key(36, "\r")
        check("дубликат по псевдониму: предложен существующий", await waitFor("Такой человек уже есть", prefix: true) != nil)
        await press("Назад")
        check("«Назад» из предложения дубликата", find("Такой человек уже есть", prefix: true) == nil)
        await key(36, "\r")
        await press("Это Марина Ковалёва")
        check("«Это он»", await until { voices().last(where: { $0.contains("\"assign\"") })?.contains("p-marina") == true })
        await press("Не сейчас")
        await press("Тимур Садыков")
        await press("Отмена")
        check("«Отмена»", await until { model.modal == nil })
        await open("revw")
        await press("Дарья Лапина, предположение")
        await press("Да, это Дарья Лапина")
        check("подтверждение предположения", await until { voices().contains { $0.contains("\"confirm\"") } })
        await press("Не сейчас")
        model.modal = nil
    }

    private func processing() async {
        section("Обработка")
        func last() -> String { log("runner.log").last ?? "" }
        func idle() async { await until(10) { !model.jobs.isBusy }; await pause(600) }
        await open("vmem")
        setSlow(true)
        await press("Расшифровать")
        check("«Расшифровать» в тулбаре", await until { model.jobs.isBusy && last().contains(id("vmem")) })
        check("идущая обработка: баннер с ходом", await waitFor("Отменить", role: "AXButton") != nil)
        await press("Отменить")
        check("«Отменить» в баннере", await until { !model.jobs.isBusy })
        await open("vmem")
        await press("Расшифровать")
        await until { model.jobs.isBusy }
        await press("Отменить обработку")
        check("«Отменить обработку» в тулбаре", await until { !model.jobs.isBusy })
        setSlow(false)

        await open("retr")
        await press("Повторить")
        check("ошибка обработки: «Повторить»", await until { last().contains(id("retr")) && !last().contains("--from-stage") }, last())
        await idle()
        for (title, stage) in [("Повторить с места остановки", ""), ("Весь процесс заново", "transcribe-mic"), ("С определения имён", "identify")] {
            await open("retr")
            let before = log("runner.log").count
            let ok = await toolbarMenu("Переобработать", [title])
            let ran = await until { log("runner.log").count > before }
            check("«Переобработать» → \(title)", ok && ran && last().contains(id("retr")) && (stage.isEmpty ? !last().contains("--from-stage") : last().hasSuffix(stage)), last())
            await idle()
        }
    }

    private func analysis() async {
        section("Разобрать")
        await open("clnt")
        func answers() -> [String] { log("analysis.log") }
        func sheet() -> Bool { driver.window.attachedSheet != nil }
        func openSheet() async {
            await press("Разобрать")
            await pause(600)
            driver.wake()
        }
        await openSheet()
        check("кнопка «Разобрать» открывает лист", sheet())
        await press("Разобрать", role: "AXButton")
        check("разбор на заглушке Claude", await until(15) { answers().last == "claude" })
        check("результат показан", await waitFor("Разобрать заново", role: "AXButton") != nil)
        board.clearContents()
        var ok = await chooseFromMenu("Ещё", ["Скопировать результат"], role: "AXMenuButton")
        check("«…» → копировать результат", ok && board.string(forType: .string)?.contains("Заглушка Claude") == true)
        ok = await chooseFromMenu("Ещё", ["ChatGPT"], role: "AXMenuButton")
        check("«…» → сервис ChatGPT", ok && AnalysisCenter.shared.service == .chatGPT)
        await press("Решения и задачи", role: "AXRadioButton")
        check("выбор шаблона", AnalysisCenter.shared.templateID == PromptTemplate.decisions.id, AnalysisCenter.shared.templateID)
        await press("Разобрать")
        check("разбор на заглушке ChatGPT", await until(15) { answers().last == "codex" })
        await until { AnalysisCenter.shared.running == nil }
        _ = await chooseFromMenu("Ещё", ["Claude"], role: "AXMenuButton")
        await press("Резюме", role: "AXRadioButton")
        setSlow(true)
        await press("Разобрать заново")
        check("«Разобрать заново»", await until { AnalysisCenter.shared.running != nil })
        await press("Отменить")
        check("отмена разбора", await until(10) { AnalysisCenter.shared.running == nil })
        setSlow(false)
        await press("Закрыть")
        check("«Закрыть»", await until { !sheet() })
        await openSheet()
        await escape()
        check("Esc закрывает лист разбора", await until { !sheet() })
    }

    private func people() async {
        section("Люди")
        model.section = .meetings
        await press("Люди", role: "AXRadioButton")
        check("переключатель «Люди»", await until { model.section == .people && !model.people.people.isEmpty })
        driver.wake()
        func voices() -> [String] { log("voices.log") }
        func person(_ pid: String) -> Person? { model.people.person(pid) }
        if let e = await waitFor("Тимур Садыков,", prefix: true) { driver.click(NSPoint(x: e.frame.midX, y: e.frame.midY)); await pause(700) }
        check("щелчок по человеку в списке", model.people.selected == "p-timur", "\(model.people.selected ?? "nil")")
        model.people.selected = "p-timur"
        await key(3, "f", .command)
        driver.type("Тим")
        check("поиск людей по псевдониму", await until { model.people.query == "Тим" && model.people.ranked.first?.id == "p-timur" })
        await escape()
        check("Esc очищает поиск людей", await until { model.people.query.isEmpty })
        driver.window.makeFirstResponder(nil)
        await pause()

        func more(_ path: [String]) async -> Bool { await toolbarMenu("Ещё", path) }
        var ok = await more(["Переименовать"])
        driver.wake()
        let field = await waitFor("Имя человека", role: "AXTextField")
        check("«…» → Переименовать открывает поле", ok && field != nil)
        await tap("Имя человека", role: "AXTextField")
        (driver.window.firstResponder as? NSText)?.selectAll(nil)
        driver.type("Тимур С.")
        await press("Сохранить")
        check("переименование", await until { person("p-timur")?.name == "Тимур С." }, person("p-timur")?.name ?? "nil")
        check("после переименования предложен пересчёт встреч", await until { if case .refresh? = model.modal { return true }; return false })
        await press("Не сейчас")
        driver.window.makeFirstResponder(nil)
        _ = await more(["Переименовать"])
        await press("Отмена")
        check("«Отмена» переименования", find("Имя человека", role: "AXTextField") == nil)

        await press("Убрать псевдоним Тим")
        check("убрать псевдоним", await until { person("p-timur")?.aliases == [] }, "\(person("p-timur")?.aliases ?? [])")
        await pause(800); driver.wake()
        await tap("Новый псевдоним", role: "AXTextField")
        driver.type("Тимон")
        await pause(800); driver.wake()   // дерево доступности обновляется не сразу
        await tap("Добавить псевдоним", role: "AXButton")
        check("добавить псевдоним кнопкой «+»", await until { person("p-timur")?.aliases.contains("Тимон") == true }, "\(person("p-timur")?.aliases ?? [])")
        await pause(800); driver.wake()
        await tap("Новый псевдоним", role: "AXTextField")
        driver.type("Тима")
        await key(36, "\r")
        check("добавить псевдоним клавишей Enter", await until { person("p-timur")?.aliases.contains("Тима") == true }, "\(person("p-timur")?.aliases ?? [])")
        check("Enter не теряет добавленный раньше псевдоним", person("p-timur")?.aliases == ["Тимон", "Тима"], "\(person("p-timur")?.aliases ?? [])")

        await press("Прослушать образец")
        check("прослушать образец", await until { model.fragments.currentKey?.hasPrefix("sample:") == true })
        await press("Остановить образец")
        check("остановить образец", await until { model.fragments.currentKey == nil })
        await press("Перейти к месту")
        check("«Перейти к месту» открывает встречу на моменте образца",
              await until { model.section == .meetings && (model.detail?.playback.time ?? 0) > 0 }, "\(model.detail?.playback.time ?? -1)")
        await pause(600)
        await press("Люди", role: "AXRadioButton")
        model.people.selected = "p-marina"; await pause(700); driver.wake()
        await press("Встречи", prefix: false)
        check("«Встречи» человека: список отфильтрован", await until { model.section == .meetings && model.personFilter == "p-marina" })
        model.personFilter = nil

        await press("Люди", role: "AXRadioButton")
        model.people.selected = "p-oleg"; await pause(700); driver.wake()
        ok = await more(["Объединить с…", "Дарья Лапина"])
        check("«…» → объединить с…", ok && model.modal != nil)
        await press("Отмена")
        check("объединение: «Отмена»", await until { model.modal == nil })
        _ = await more(["Объединить с…", "Дарья Лапина"])
        await press("Объединить")
        check("объединение людей", await until { person("p-oleg") == nil && person("p-darya")?.aliases.contains("Олег Нестеров") == true })
        await press("Не сейчас")
        model.people.selected = "p-ilya"; await pause(700); driver.wake()
        ok = await more(["Удалить…"])
        check("«…» → Удалить…", ok && model.modal != nil)
        await press("Удалить")
        check("удаление человека", await until { person("p-ilya") == nil && voices().contains { $0.contains("\"delete\"") } })
        await press("Не сейчас")
        model.modal = nil
        await press("Встречи", role: "AXRadioButton")
        check("переключатель «Встречи»", model.section == .meetings)
    }

    private func models() async {
        section("Модели")
        await open("plan")
        let root = home.appendingPathComponent("models")
        try? FileManager.default.removeItem(at: root)
        model.models.refresh()
        check("нет моделей: баннер", await waitFor("Подробнее", role: "AXButton") != nil)
        func installs() -> Int { log("runner.log").filter { $0.hasPrefix("--install-model") }.count }
        await press("Скачать")
        check("«Скачать» в баннере", await until { installs() == 1 && model.jobs.isBusy })
        await press("Отменить")
        check("«Отменить» загрузку", await until(10) { !model.jobs.isBusy && model.jobs.modelProblem != nil })
        await press("Повторить")
        check("«Повторить» после отмены", await until { installs() == 2 })
        await press("Отменить")
        await until(10) { !model.jobs.isBusy }
        await press("Скрыть сообщение")
        check("«Скрыть сообщение» о загрузке", model.jobs.modelProblem == nil)
        await press("Подробнее")
        check("«Подробнее» открывает лист", await until { driver.window.attachedSheet != nil })
        await press("Проверить обновления")
        check("«Проверить обновления»", await until(10) { log("runner.log").contains("--check-models") && !model.jobs.isBusy })
        await press("Готово")
        check("«Готово» закрывает лист", await until { driver.window.attachedSheet == nil })

        // Две установленные модели расшифровки: выбор и удаление.
        for (engine, name) in [("whisperkit", "large-v3-turbo"), ("whisperkit", "large-v3"), ("fluidaudio", "community-1")] {
            let dir = root.appendingPathComponent("\(engine)/\(name)")
            let revision = dir.appendingPathComponent("r1")
            try? FileManager.default.createDirectory(at: revision, withIntermediateDirectories: true)
            try? #"{"revision":"r1","files":{"model.bin":1048576}}"#.write(to: revision.appendingPathComponent("inventory.json"), atomically: true, encoding: .utf8)
            try? #"{"schema":1,"revision":"r1"}"#.write(to: dir.appendingPathComponent("active.json"), atomically: true, encoding: .utf8)
        }
        model.models.refresh()
        await pause(800)
        if await choose(["Модели…"], in: NSApp.mainMenu) { check("меню «Библиотека» → «Модели…»", await until { driver.window.attachedSheet != nil }) }
        else { check("меню «Библиотека» → «Модели…»", false) }
        await pause(800); driver.wake()
        await press("Использовать")
        check("выбор модели «Использовать»", await until { model.models.state?.selectedASR.id == "large-v3" }, model.models.state?.selectedASR.id ?? "nil")
        await pause(600); driver.wake()
        let selected = model.models.state?.installed.first { $0.ref.id == "large-v3-turbo" }?.ref.title ?? ""
        let opener = "Действия с моделью «\(selected)»"
        var ok = await chooseFromMenu(opener, ["Удалить…"])
        let cancel = await waitFor("Отмена", role: "AXButton")
        check("«…» → Удалить… (вопрос)", ok && cancel != nil)
        let before = log("runner.log").count
        await press("Отмена")
        check("удаление: «Отмена» ничего не запускает", log("runner.log").count == before)
        ok = await chooseFromMenu(opener, ["Удалить…"])
        await press("Удалить")
        check("удаление модели", await until(10) { log("runner.log").contains { $0.hasPrefix("--remove-model large-v3-turbo") } })
        await press("Готово")
    }

    private func choose(_ path: [String], in menu: NSMenu?) async -> Bool {
        guard let title = path.first, let menu else { return false }
        for top in menu.items {
            if let sub = top.submenu, let index = sub.items.firstIndex(where: { $0.title == title }) {
                sub.performActionForItem(at: index)
                await pause()
                return true
            }
        }
        return false
    }
}

/// Перетаскивание файла для проверки: только то, что спрашивает вид-приёмник.
@MainActor
private final class PressDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    let draggingDestinationWindow: NSWindow?
    let draggingLocation: NSPoint

    init(pasteboard: NSPasteboard, window: NSWindow, location: NSPoint) {
        draggingPasteboard = pasteboard
        draggingDestinationWindow = window
        draggingLocation = location
    }

    var draggingSourceOperationMask: NSDragOperation { [.copy, .generic, .link] }
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}
