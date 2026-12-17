import AppKit
import Carbon.HIToolbox

/// Глобальные сочетания через Carbon RegisterEventHotKey: не требуют права «Универсальный доступ»
/// и не создают таймеров — система сама присылает событие в очередь главного потока.
@MainActor
final class HotKeys {
    enum Action: UInt32, CaseIterable {
        case toggleRecording = 1   // ⌃⌥⌘R
        case showControl = 2       // ⌃⌥⌘M
        case toggleBadge = 3       // ⌃⌥⌘H
    }

    static let modifiers = UInt32(cmdKey | optionKey | controlKey)
    static let signature: OSType = 0x4352_6563   // 'CRec'

    static func keyCode(_ a: Action) -> UInt32 {
        switch a {
        case .toggleRecording: return UInt32(kVK_ANSI_R)
        case .showControl: return UInt32(kVK_ANSI_M)
        case .toggleBadge: return UInt32(kVK_ANSI_H)
        }
    }

    static let help = "⌃⌥⌘R — начать/остановить запись, ⌃⌥⌘M — окно управления, ⌃⌥⌘H — скрыть/показать плашку записи"

    var onAction: ((Action) -> Void)?
    private var refs: [EventHotKeyRef] = []
    private var handler: EventHandlerRef?
    private(set) var registered: Set<Action> = []

    /// true, если зарегистрированы все сочетания (сочетание может быть занято другим приложением).
    @discardableResult
    func register() -> Bool {
        guard handler == nil else { return registered.count == Action.allCases.count }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let me = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let err = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                        nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard err == noErr, id.signature == HotKeys.signature, let action = Action(rawValue: id.id) else {
                return OSStatus(eventNotHandledErr)
            }
            let keys = Unmanaged<HotKeys>.fromOpaque(userData).takeUnretainedValue()
            MainActor.assumeIsolated { keys.onAction?(action) }
            return noErr
        }, 1, &spec, me, &handler)

        for action in Action.allCases {
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(Self.keyCode(action), Self.modifiers,
                                             EventHotKeyID(signature: Self.signature, id: action.rawValue),
                                             GetApplicationEventTarget(), 0, &ref)
            if status == noErr, let ref { refs.append(ref); registered.insert(action) }
        }
        return registered.count == Action.allCases.count
    }

    func unregister() {
        refs.forEach { UnregisterEventHotKey($0) }
        refs = []
        registered = []
        if let handler { RemoveEventHandler(handler) }
        handler = nil
    }
}
