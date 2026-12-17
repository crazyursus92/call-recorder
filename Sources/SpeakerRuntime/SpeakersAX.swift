import AppKit
import ApplicationServices

struct SpeakerAXSnapshot {
    var attributes: [String: [String: String]] = [:]
    var complete = true
    var errors = 0
}

// Обход итеративный: глубина не ограничена стеком Swift. Все AX-атрибуты читаются одним batch на элемент.
func speakerAXSnapshot(_ root: AXUIElement, timeout: Float, budget: Double) -> SpeakerAXSnapshot {
    var result = SpeakerAXSnapshot()
    var pending: [(AXUIElement, String)] = [(root, "/application")]
    var seen: [CFHashCode: [(AXUIElement, String)]] = [:]
    let deadline = speakerTime() + budget
    while let (element, path) = pending.popLast() {
        if speakerTime() >= deadline { result.complete = false; break }
        let hash = CFHash(element)
        if let prior = seen[hash]?.first(where: { CFEqual($0.0, element) }) {
            result.attributes[path] = ["$reference": prior.1]; continue
        }
        seen[hash, default: []].append((element, path))
        AXUIElementSetMessagingTimeout(element, timeout)
        var namesRef: CFArray?
        let status = AXUIElementCopyAttributeNames(element, &namesRef)
        guard status == .success, let names = namesRef as? [String] else {
            result.attributes[path] = ["$error": "attributeNames AXError \(status.rawValue)"]
            result.errors += 1; result.complete = false; continue
        }
        var valuesRef: CFArray?
        let copied = AXUIElementCopyMultipleAttributeValues(element, names as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &valuesRef)
        guard copied == .success, let values = valuesRef as? [AnyObject], values.count == names.count else {
            result.attributes[path] = ["$error": "attributeValues AXError \(copied.rawValue)"]
            result.errors += 1; result.complete = false; continue
        }
        var attributes: [String: String] = [:]
        for (name, value) in zip(names, values) { attributes[name] = speakerAXValue(value) }
        result.attributes[path] = attributes
        let childKey = path == "/application" && names.contains(kAXWindowsAttribute) ? kAXWindowsAttribute : kAXChildrenAttribute
        if let index = names.firstIndex(of: childKey) {
            let value = values[index]
            if CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetType(unsafeBitCast(value, to: AXValue.self)) == .axError {
                result.errors += 1; result.complete = false
            }
            if let children = value as? [AnyObject] {
                for (offset, child) in children.enumerated().reversed() where CFGetTypeID(child) == AXUIElementGetTypeID() {
                    pending.append((unsafeBitCast(child, to: AXUIElement.self), path + "/\(childKey)[\(offset)]"))
                }
            }
        }
    }
    return result
}

private func speakerAXValue(_ value: AnyObject, nested: Bool = false) -> String {
    let type = CFGetTypeID(value)
    if type == AXUIElementGetTypeID() { return "<AXUIElement>" }
    if type == AXValueGetTypeID() {
        let ax = unsafeBitCast(value, to: AXValue.self)
        switch AXValueGetType(ax) {
        case .cgPoint:
            var point = CGPoint.zero; AXValueGetValue(ax, .cgPoint, &point); return "point(\(point.x),\(point.y))"
        case .cgSize:
            var size = CGSize.zero; AXValueGetValue(ax, .cgSize, &size); return "size(\(size.width),\(size.height))"
        case .cgRect:
            var rect = CGRect.zero; AXValueGetValue(ax, .cgRect, &rect); return "rect(\(rect.origin.x),\(rect.origin.y),\(rect.width),\(rect.height))"
        case .cfRange:
            var range = CFRange(); AXValueGetValue(ax, .cfRange, &range); return "range(\(range.location),\(range.length))"
        case .axError:
            var error = AXError.success; AXValueGetValue(ax, .axError, &error); return "<AXError \(error.rawValue)>"
        default: return "<AXValue>"
        }
    }
    if let values = value as? [AnyObject] {
        if nested { return "<array count=\(values.count)>" }
        let text = values.prefix(256).map { speakerAXValue($0, nested: true) }.joined(separator: ", ")
        return "[\(text)]" + (values.count > 256 ? " <truncated count=\(values.count)>" : "")
    }
    if let value = value as? NSAttributedString { return value.string }
    if let value = value as? String { return value.count > 65536 ? String(value.prefix(65536)) + " <truncated>" : value }
    if let value = value as? NSNumber { return value.stringValue }
    if type == CFNullGetTypeID() { return "null" }
    // Не печатаем адреса объектов: они меняются и создают ложные diff.
    return "<CFType \(type)>"
}

func speakerAXDiff(previous: [String: [String: String]], current: SpeakerAXSnapshot, t: Double) -> [[String: Any]] {
    var events: [[String: Any]] = []
    for path in current.attributes.keys.sorted() {
        for (name, value) in current.attributes[path]!.sorted(by: { $0.key < $1.key }) where previous[path]?[name] != value {
            events.append(["type": "attribute", "t": t, "path": path, "attribute": name,
                           "old": previous[path]?[name] as Any? ?? NSNull(), "value": value])
        }
    }
    if current.complete {
        for path in previous.keys.sorted() {
            for name in previous[path]!.keys.sorted() where current.attributes[path]?[name] == nil {
                events.append(["type": "removed", "t": t, "path": path, "attribute": name, "value": NSNull()])
            }
        }
    }
    return events
}

func runSpeakerAX(_ options: SpeakerOptions) throws {
    guard AXIsProcessTrusted() else {
        throw SpeakerProbeError.message("Нет доступа Accessibility. Откройте Системные настройки → Конфиденциальность и безопасность → Универсальный доступ. Разрешите Terminal/iTerm/приложению терминала, из которого запущен callrec (при отдельной записи в списке — самому callrec: \(CommandLine.arguments[0])). Перезапустите терминал и повторите. Право CallRecorder.app не означает право этого CLI. Пробник не запрашивает микрофон и не меняет TCC.")
    }
    let app = try speakerApplication(options)
    let output = try SpeakerOutput(path: options.out)
    let root = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(root, options.axTimeout)
    let cancellation = SpeakerCancellation()
    if options.app == "telemost" {
        // Один раз за запуск; повторное включение каждый тик может тормозить Chromium.
        for attribute in ["AXManualAccessibility", "AXEnhancedUserInterface"] {
            let status = AXUIElementSetAttributeValue(root, attribute as CFString, kCFBooleanTrue)
            var after: CFTypeRef?
            let readback = AXUIElementCopyAttributeValue(root, attribute as CFString, &after)
            try output.emit(["type": "enableAX", "attribute": attribute, "status": status.rawValue,
                             "readbackStatus": readback.rawValue, "value": after.map { speakerAXValue($0) } ?? "unavailable"])
        }
        cancellation.wait(until: speakerTime() + 2.2)
        for attribute in ["AXManualAccessibility", "AXEnhancedUserInterface"] {
            var value: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(root, attribute as CFString, &value)
            try output.emit(["type": "AXReady", "attribute": attribute, "status": status.rawValue,
                             "value": value.map { speakerAXValue($0) } ?? "unavailable"])
        }
    }
    let start = speakerTime(), cpu = speakerCPU()
    try output.emit(["type": "session", "startedAt": speakerDate(), "monotonicStart": start,
                     "pid": app.processIdentifier, "app": options.bundleID, "interval": 1,
                     "axTimeout": options.axTimeout, "scanBudget": options.scanBudget])
    var previous: [String: [String: String]] = [:], iteration = 0
    repeat {
        guard !cancellation.stopped else { break }
        guard !app.isTerminated else { throw SpeakerProbeError.message("Приложение завершилось") }
        let tick = speakerTime()
        let snapshot = autoreleasepool { speakerAXSnapshot(root, timeout: options.axTimeout, budget: options.scanBudget) }
        for event in speakerAXDiff(previous: previous, current: snapshot, t: tick - start) { try output.emit(event) }
        previous = snapshot.attributes
        // Статистика отдельно от diff: видно неполные обходы и пропущенные интервалы.
        speakerLog(String(format: "AX t=%.3f nodes=%d complete=%@ errors=%d scan_ms=%.2f", tick - start,
                          snapshot.attributes.count, snapshot.complete.description, snapshot.errors, (speakerTime() - tick) * 1000))
        guard let seconds = options.seconds else { break }
        iteration = max(iteration + 1, Int((speakerTime() - start).rounded(.up)))
        let next = start + Double(iteration)
        cancellation.wait(until: min(start + seconds, next))
    } while speakerTime() < start + (options.seconds ?? 0)
    let wall = max(0.000001, speakerTime() - start)
    try output.emit(["type": "summary", "wall_sec": wall, "cpu_sec": speakerCPU() - cpu,
                     "cpu_percent": 100 * (speakerCPU() - cpu) / wall])
}
