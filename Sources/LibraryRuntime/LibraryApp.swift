import AppKit
import LibraryKit
import SettingsBridge
import SwiftUI

/// Параметры запуска: `--library [<recording_id>] [--models]` и отладочные `--snapshot <png> --appearance light|dark --seek <сек>`.
/// Для снимков моделей: `--runner <заглушка>` вместо программы и `--do download|cancel|check` (только вместе с ней).
struct LibraryLaunch: Equatable {
    var meetingID: String?
    var snapshot: String?
    var dark: Bool?
    var seek: Double?
    var play: Double?       // проба воспроизведения: секунд играть перед снимком
    var keys: [String] = [] // проба клавиатуры: space, left, right, optright, cmdf
    var models = false      // открыть лист «Модели»
    var size: NSSize?       // размер окна для снимка: `--size 820x600`
    var runner: String?
    var press: String?
    var selfTest: String?   // проверка нажатий: куда писать отчёт (только с `--snapshot` и тестовой папкой)
    var scene: [String] = [] // отладочные шаги для снимков: people, whois:<id>[:type:<текст>|:create:<текст>|:choose|:confirm|:clear], delete, merge, refresh

    init(arguments: [String]) {
        var it = arguments.makeIterator()
        while let a = it.next() {
            switch a {
            case "--snapshot": snapshot = it.next()
            case "--appearance": dark = it.next() == "dark"
            case "--seek": seek = it.next().flatMap(Double.init)
            case "--play": play = it.next().flatMap(Double.init)
            case "--keys": keys = (it.next() ?? "").split(separator: ",").map(String.init)
            case "--scene": scene = (it.next() ?? "").split(separator: ";").map(String.init)
            case "--library": continue
            case "--size":
                let parts = (it.next() ?? "").split(separator: "x").compactMap { Double($0) }
                if parts.count == 2 { size = NSSize(width: parts[0], height: parts[1]) }
            case "--models": models = true
            case "--runner": runner = it.next()
            case "--do": press = it.next()
            case "--press-test": selfTest = it.next()
            default: if MeetingID.isValid(a) { meetingID = a }
            }
        }
    }
}

@MainActor
final class LibraryApp: NSObject, NSApplicationDelegate, NSWindowDelegate {
    static let tokenEnv = "CALLRECORDER_CONTROL_TOKEN"
    static let parentEnv = "CALLRECORDER_PARENT_PID"
    static let urlForward = Notification.Name("org.aozhiganov.callrecorder.url.forward")
    static let controlCommand = Notification.Name("org.aozhiganov.callrecorder.control.command")
    static let openMeeting = Notification.Name("org.aozhiganov.callrecorder.library.open")

    private let launch: LibraryLaunch
    private var model: LibraryModel!
    private var window: NSWindow?
    private var parentWatch: DispatchSourceProcess?
    private var keyMonitor: Any?
    private var openObserver: NSObjectProtocol?
    private let launchedAt = Date()

    init(launch: LibraryLaunch) { self.launch = launch }

    static func run(arguments: [String]) -> Int32 {
        let app = NSApplication.shared
        let delegate = LibraryApp(launch: LibraryLaunch(arguments: arguments))
        app.delegate = delegate
        DockPresence.window(automated: delegate.launch.snapshot != nil || delegate.launch.selfTest != nil).apply(to: app)
        if delegate.launch.snapshot != nil { forceActiveAppearance() }
        withExtendedLifetime(delegate) { app.run() }
        return 0
    }

    /// Только для снимков: фоновому процессу система фокус не отдаёт, а окно и его листы должны выглядеть активными.
    static func forceActiveAppearance() {
        let yes: @convention(block) (AnyObject) -> Bool = { _ in true }
        for name in ["_hasActiveAppearance", "hasKeyAppearance", "hasMainAppearance"] {
            guard let method = class_getInstanceMethod(NSWindow.self, NSSelectorFromString(name)) else { continue }
            method_setImplementation(method, imp_implementationWithBlock(yes))
        }
    }

    private var token: String { ProcessInfo.processInfo.environment[Self.tokenEnv] ?? "" }

    /// Ссылку callrecorder://, которую система доставила этому процессу (один bundle ID), пересылаем основному.
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleURL(_:reply:)),
                                                     forEventClass: AEEventClass(kInternetEventClass),
                                                     andEventID: AEEventID(kAEGetURL))
    }

    @objc private func handleURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let url = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue, !token.isEmpty else { return }
        DistributedNotificationCenter.default().postNotificationName(Self.urlForward, object: nil,
                                                                     userInfo: ["url": url, "token": token], deliverImmediately: true)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        // Отладочная подмена `--voices` — только вместе с `--snapshot`, чтобы окно можно было проверить без реального банка.
        let voices = launch.snapshot != nil ? ProcessInfo.processInfo.environment["CALLRECORDER_VOICES_EXECUTABLE"].map { URL(fileURLWithPath: $0) } : nil
        model = LibraryModel(executable: launch.runner.map { URL(fileURLWithPath: $0) } ?? executable, voicesExecutable: voices)
        if let dark = launch.dark { NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua) }
        NSApp.mainMenu = makeMenu()
        makeWindow()
        model.start()
        model.recorder.connect()
        if let id = launch.meetingID { model.open(meetingID: id) }
        if launch.models { model.models.show() }
        installKeys()
        watchParent()
        listenForOpenRequests()
        NSApp.activate(ignoringOtherApps: true)
        if let report = launch.selfTest { startPressRun(report) }
        else if let path = launch.snapshot { scheduleSnapshot(path) }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        model?.foldersMayHaveChanged()
        model?.recorder.refresh()
    }
    func applicationWillTerminate(_ notification: Notification) { model?.recorder.disconnect(); model?.stop() }
    func windowShouldClose(_ sender: NSWindow) -> Bool { confirmInterruptingDownload() }
    func windowWillClose(_ notification: Notification) { NSApp.terminate(nil) }

    /// Загрузка живёт вместе с окном: спрашиваем, прежде чем прервать её.
    private func confirmInterruptingDownload() -> Bool {
        guard case .installing = model.jobs.job?.kind else { return true }
        let alert = NSAlert()
        alert.messageText = "Идёт загрузка модели"
        alert.informativeText = "Если закрыть окно, загрузка прервётся и скачивать придётся заново."
        alert.addButton(withTitle: "Не закрывать")
        alert.addButton(withTitle: "Прервать и закрыть")
        return alert.runModal() == .alertSecondButtonReturn
    }

    @objc private func quit() { if confirmInterruptingDownload() { terminate() } }

    /// С открытым листом AppKit не даёт выйти: сначала убираем его.
    private func terminate() {
        if let sheet = window?.attachedSheet { window?.endSheet(sheet) }
        NSApp.terminate(nil)
    }
    @objc private func showModels() { model.models.show() }

    // MARK: Окно

    private func makeWindow() {
        let host = NSHostingController(rootView: LibraryRootView(model: model))
        host.sizingOptions = []   // размер окна задаём сами; содержимое не должно его менять
        let w = NSWindow(contentViewController: host)
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        w.toolbarStyle = .unified
        w.title = "Библиотека встреч"
        w.setContentSize((launch.snapshot != nil ? launch.size : nil) ?? NSSize(width: 1100, height: 700))
        w.minSize = NSSize(width: 820, height: 520)
        w.isReleasedWhenClosed = false
        w.delegate = self
        if launch.snapshot == nil { w.setFrameAutosaveName("LibraryWindow") }
        w.center()
        w.makeKeyAndOrderFront(nil)
        window = w
        // SwiftUI отдаёт начальный фокус полю поиска; пусть окно стартует без активного ввода (пробел сразу играет).
        for delay in [0.0, 0.25] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak w] in w?.makeFirstResponder(nil) }
        }
    }

    private func watchParent() {
        let env = ProcessInfo.processInfo.environment
        guard let raw = env[Self.parentEnv], let pid = pid_t(raw), pid > 1 else { return }
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.terminate() } }
        source.resume()
        parentWatch = source
        if kill(pid, 0) != 0, errno != EPERM { DispatchQueue.main.async { [weak self] in self?.terminate() } }
    }

    /// Основной процесс просит открыть другую встречу в уже открытом окне.
    private func listenForOpenRequests() {
        openObserver = DistributedNotificationCenter.default().addObserver(forName: Self.openMeeting, object: nil, queue: .main) { [weak self] n in
            let info = n.userInfo
            MainActor.assumeIsolated {
                guard let self, !self.token.isEmpty, info?["token"] as? String == self.token else { return }
                if let id = info?["id"] as? String { self.model.open(meetingID: id) }
                if info?["models"] != nil { self.model.models.show() }
                self.window?.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    // MARK: Клавиатура

    /// Пробел и стрелки ←/→ управляют плеером, кроме случаев, когда пользователь печатает в поле.
    private func installKeys() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            // В поле поиска с текстом пробел и стрелки — обычный ввод; пустое поле их не использует.
            if let r = self.window?.firstResponder as? NSText, !r.string.isEmpty { return event }
            let mods = event.modifierFlags.intersection([.command, .control, .shift, .option])
            guard self.model.modal == nil, self.model.section == .meetings, let detail = self.model.detail else { return event }
            switch event.keyCode {
            case 49 where mods.isEmpty: detail.togglePlay()
            case 123 where mods.isEmpty || mods == .option: detail.skip(mods.isEmpty ? -5 : -30)
            case 124 where mods.isEmpty || mods == .option: detail.skip(mods.isEmpty ? 5 : 30)
            default: return event
            }
            return nil
        }
    }

    // MARK: Меню

    private func makeMenu() -> NSMenu {
        let main = NSMenu()
        func add(_ title: String, _ items: [NSMenuItem]) {
            let item = NSMenuItem(); main.addItem(item)
            let menu = NSMenu(title: title); item.submenu = menu
            items.forEach(menu.addItem)
        }
        func item(_ title: String, _ action: Selector?, _ key: String = "", target: AnyObject? = nil, mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.target = target; i.keyEquivalentModifierMask = mods
            return i
        }
        add("Библиотека", [item("Загрузить аудиофайл…", #selector(importAudio), "o", target: self),
                           item("Модели…", #selector(showModels), target: self),
                           .separator(),
                           item("Закрыть окно", #selector(NSWindow.performClose(_:)), "w"),
                           item("Завершить", #selector(quit), "q", target: self)])
        add("Правка", [item("Копировать", #selector(NSText.copy(_:)), "c"),
                       item("Выбрать всё", #selector(NSText.selectAll(_:)), "a"),
                       .separator(),
                       item("Найти…", #selector(focusSearch), "f", target: self)])
        add("Воспроизведение", [item("Пуск / пауза", #selector(togglePlay), target: self),
                                item("Назад на 5 секунд", #selector(back), target: self),
                                item("Вперёд на 5 секунд", #selector(forward), target: self)])
        return main
    }

    @objc private func importAudio() { model.importer.choose(for: model) }
    @objc private func focusSearch() { model.focusSearch() }
    @objc private func togglePlay() { model.detail?.togglePlay() }
    @objc private func back() { model.detail?.skip(-5) }
    @objc private func forward() { model.detail?.skip(5) }

    /// Отладочная имитация нажатия через `NSApp.sendEvent`: проходит тот же путь, что и настоящее (локальный монитор, меню).
    private func press(_ name: String) {
        let left = String(UnicodeScalar(NSLeftArrowFunctionKey)!), right = String(UnicodeScalar(NSRightArrowFunctionKey)!)
        let spec: (UInt16, String, NSEvent.ModifierFlags)
        switch name {
        case "space": spec = (49, " ", [])
        case "left": spec = (123, left, [])
        case "right": spec = (124, right, [])
        case "optright": spec = (124, right, .option)
        case "cmdf": spec = (3, "f", .command)
        default: return
        }
        guard let w = window, let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: spec.2,
                                                       timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
                                                       context: nil, characters: spec.1, charactersIgnoringModifiers: spec.1,
                                                       isARepeat: false, keyCode: spec.0) else { return }
        NSApp.sendEvent(e)
    }

    // MARK: Проверка нажатий

    private func startPressRun(_ report: String) {
        guard launch.snapshot != nil, launch.runner != nil, let window,
              let run = PressRun(model: model, window: window, report: URL(fileURLWithPath: report)) else {
            FileHandle.standardError.write(Data("--press-test: нужны --snapshot, --runner и тестовая папка CALLRECORDER_HOME с меткой .press-test-data\n".utf8))
            exit(2)
        }
        Task { @MainActor in
            let failed = await run.run()
            if failed > 0 { exit(1) }
            terminate()
        }
    }

    // MARK: Сцены для снимков

    private func runScene() async {
        func wait(_ ms: UInt64 = 700) async { try? await Task.sleep(nanoseconds: ms * 1_000_000) }
        for step in launch.scene {
            let parts = step.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
            switch parts[0] {
            case "people":
                model.section = .people
                await wait(900)
                if parts.count > 1 { model.people.selected = model.people.ranked.first { $0.name == parts[1] }?.id }
                else { model.people.selected = model.people.ranked.first?.id }
            case "whois":
                guard let d = model.detail, case .loaded(let p) = d.content, parts.count > 1,
                      let info = p.speakers.first(where: { $0.id == parts[1] }) else {
                    FileHandle.standardError.write(Data("scene whois: speaker not found, parts=\(parts) detail=\(model.detail?.id ?? "nil")\n".utf8)); break }
                let w = WhoIsModel(speaker: info, meeting: d, library: model)
                model.modal = .whoIs(w)
                await wait(900)
                if parts.count > 2 {
                    switch parts[2] {
                    case "type": w.query = parts.count > 3 ? parts[3] : ""
                    case "create": w.query = parts.count > 3 ? parts[3] : ""; w.createNew()
                    case "choose": if let first = w.matches.first { w.choose(first) }
                    case "confirm": w.confirmGuess()
                    case "clear": w.clearName()
                    default: break
                    }
                }
            case "delete": if let p = model.people.person(model.people.selected) { model.modal = .deletePerson(p) }
            case "merge":
                let list = model.people.ranked
                if let p = model.people.person(model.people.selected), let other = list.first(where: { $0.id != p.id }) { model.modal = .mergePeople(source: p, target: other) }
            case "analysis": if let d = model.detail { AnalysisCenter.shared.open(d.id) }
            case "refresh": model.offerRefresh()
            case "refresh-run": if case .refresh(let r)? = model.modal { r.start() }
            case "recorder":
                // Снимки без основного приложения: состояние записи подставляется.
                let state = parts.count > 1 ? parts[1] : "idle"
                model.recorder.apply(.init(phase: state == "recording" ? .recording : .idle, autoRecord: state != "off",
                                           source: "Zoom", startedAt: Date().addingTimeInterval(-754),
                                           error: state == "error" ? "Не удалось начать запись: нет доступа к микрофону." : nil,
                                           upload: "Загрузка: очередь пуста", iconHidden: state == "hidden"))
                // recorder:permission — нет разрешения на системный звук; recorder:granted — выдано, нужен перезапуск.
                if state == "permission" || state == "granted", var s = model.recorder.status {
                    s.error = "Запись не началась: нужно разрешение «Запись экрана и системного звука»."
                    s.permission = "systemAudio"; s.permissionNeedsRestart = state == "granted"; s.supportsRestart = true
                    model.recorder.apply(s)
                }
            case "filter": if parts.count > 1 { model.personFilter = model.filterablePeople.first { $0.name == parts[1] }?.id }
            default: break
            }
            await wait(parts[0] == "refresh-run" ? 1500 : 900)
            FileHandle.standardError.write(Data("scene \(parts[0]): modal=\(model.modal?.id ?? "nil") people=\(model.people.people.count)\n".utf8))
        }
    }

    // MARK: Снимок собственного окна (для проверки интерфейса без записи экрана)

    private func scheduleSnapshot(_ path: String) {
        Task { @MainActor in
            for _ in 0..<600 {
                try? await Task.sleep(nanoseconds: 20_000_000)
                if !model.isLoading, launch.meetingID == nil || model.detail?.isReady == true { break }
            }
            FileHandle.standardError.write(Data("ready: \(model.meetings.count) meetings after \(Int(Date().timeIntervalSince(launchedAt) * 1000)) ms from launch\n".utf8))
            if launch.runner != nil {
                for _ in 0..<200 where model.models.state == nil { try? await Task.sleep(nanoseconds: 20_000_000) }
                let targets = model.models.targets(for: model.models.state?.missing ?? [])
                if launch.press == "download" || launch.press == "cancel" { model.jobs.install(targets) }
                if launch.press == "cancel" {
                    try? await Task.sleep(nanoseconds: 700_000_000)
                    model.jobs.cancelModels()
                }
                if launch.press == "check" { model.jobs.checkModels() }
                if launch.press == "process" { model.detail?.process(nil) }
            }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await runScene()
            if let seek = launch.seek { model.detail?.seek(to: seek); try? await Task.sleep(nanoseconds: 700_000_000) }
            for key in launch.keys {
                press(key)
                try? await Task.sleep(nanoseconds: 400_000_000)
                if let d = model.detail {
                    FileHandle.standardError.write(Data("key \(key): time=\(d.playback.time) playing=\(d.playback.isPlaying) searchToken=\(model.searchFocusToken)\n".utf8))
                }
            }
            if let play = launch.play, let d = model.detail {
                d.togglePlay()
                try? await Task.sleep(nanoseconds: UInt64(play * 1_000_000_000))
                FileHandle.standardError.write(Data("played: time=\(d.playback.time) playing=\(d.playback.isPlaying) line=\(String(describing: d.cursor.index))\n".utf8))
            }
            // Снимок только собственного окна (разрешение «Запись экрана» для своих окон не нужно).
            // Лист — отдельное окно: если он открыт, снимаем его.
            if let w = window?.attachedSheet ?? window, let image = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(w.windowNumber),
                                                                   [.boundsIgnoreFraming, .bestResolution]) {
                try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
            terminate()
        }
    }
}
