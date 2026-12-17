import Foundation

enum DiagnosticIsolation {
    static let scopeVariable = "CALLRECORDER_DIAGNOSTIC_SCOPE"
    static let disabledVariable = "CALLRECORDER_DIAGNOSTIC_DISABLED_COMPONENTS"
    static var scope: String? {
        guard let value = getenv(scopeVariable) else { return nil }
        let text = String(cString: value)
        return text.isEmpty ? nil : text
    }
    static var isActive: Bool { scope != nil }
    static func isDisabled(_ component: DiagnosticComponent) -> Bool {
        guard isActive, let value = getenv(disabledVariable) else { return false }
        return String(cString: value).split(separator: ",").contains(Substring(component.rawValue))
    }
    static func notification(_ name: String) -> Notification.Name {
        Notification.Name(scope.map { name + ".diagnostic." + $0 } ?? name)
    }
}

protocol AppPreferences: AnyObject {
    func register(defaults: [String: Any])
    func set(_ value: Any?, forKey key: String)
    func bool(forKey key: String) -> Bool
    func object(forKey key: String) -> Any?
    func integer(forKey key: String) -> Int
    func double(forKey key: String) -> Double
    func string(forKey key: String) -> String?
    func stringArray(forKey key: String) -> [String]?
    @discardableResult func synchronize() -> Bool
}
extension UserDefaults: AppPreferences {}

// В диагностике настройки только в памяти, без чтения/записи настоящего preferences domain.
final class DiagnosticPreferences: AppPreferences {
    private let lock = NSLock()
    private var values: [String: Any]
    init(values: [String: Any] = [:]) { self.values = values }
    func register(defaults: [String: Any]) {
        lock.lock(); defer { lock.unlock() }
        values.merge(defaults) { current, _ in current }
    }
    func set(_ value: Any?, forKey key: String) {
        lock.lock(); defer { lock.unlock() }; values[key] = value
    }
    private func value(_ key: String) -> Any? {
        lock.lock(); defer { lock.unlock() }; return values[key]
    }
    func bool(forKey key: String) -> Bool { (value(key) as? NSNumber)?.boolValue ?? false }
    func object(forKey key: String) -> Any? { value(key) }
    func integer(forKey key: String) -> Int { (value(key) as? NSNumber)?.intValue ?? 0 }
    func double(forKey key: String) -> Double { (value(key) as? NSNumber)?.doubleValue ?? 0 }
    func string(forKey key: String) -> String? { value(key) as? String }
    func stringArray(forKey key: String) -> [String]? { value(key) as? [String] }
    @discardableResult func synchronize() -> Bool { true }
}
