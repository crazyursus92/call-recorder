import Foundation

/// Общие правила канала «основной процесс ↔ окно Библиотеки».
/// Команды окна и состояние основного процесса несут токен, которым основной процесс запустил окно.
/// Так окно слушает только своё приложение: если на Mac запущены две копии CallRecorder
/// (установленная и сборка из папки проекта), чужое состояние не перебивает своё.
public enum ControlChannel {
    public static let tokenKey = "token"
    /// Сколько ждать ответа на команду, прежде чем сказать, что приложение не ответило.
    public static let replyTimeout: TimeInterval = 4

    /// Сообщение от своего основного процесса: токен совпадает и не пустой.
    public static func isOurs(_ info: [AnyHashable: Any]?, token: String) -> Bool {
        guard !token.isEmpty, let value = info?[tokenKey] as? String else { return false }
        return value == token
    }

    public static func signed(_ info: [String: Any], token: String) -> [String: Any] {
        var out = info
        out[tokenKey] = token
        return out
    }
}
