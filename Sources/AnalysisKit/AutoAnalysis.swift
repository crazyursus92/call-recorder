import Foundation
import LibraryKit
import LLMKit
import SettingsBridge

/// Разбор после расшифровки без нажатия «Разобрать»: включается в настройках, по умолчанию выключен.
/// Делает «Резюме» и «Решения и задачи» — их показывают вкладки встречи.
public enum AutoAnalysis {
    /// Ключи UserDefaults: переключатель в настройках и сервис, общий с листом «Разобрать».
    public static let enabledKey = AnalysisSettings.enabledKey
    public static let serviceKey = AnalysisSettings.serviceKey
    public static let templates: [PromptTemplate] = [.summary, .decisions]

    public struct Outcome: Equatable, Sendable {
        public var template: String
        /// nil — разбор сохранён.
        public var error: String?
    }

    public static func service(_ raw: String?) -> AnalysisService { raw.flatMap(AnalysisService.init) ?? .claude }

    /// Шаблоны, которым нужен разбор: результата нет или он сделан по прежней расшифровке.
    /// Без расшифровки — ничего.
    public static func pending(in directory: URL) -> [PromptTemplate] {
        guard let fingerprint = AnalysisStore.transcriptFingerprint(directory) else { return [] }
        let records = AnalysisStore.load(directory)
        return templates.filter { template in
            !records.contains { $0.template == template.id && $0.transcriptSHA256 == fingerprint }
        }
    }

    /// Шаблоны по очереди. Если разбирать нечего или некуда сохранить, следующий не запускается.
    public static func run(meeting: MeetingSummary, service: AnalysisService, runner: AnalysisRunner) async -> [Outcome] {
        var outcomes: [Outcome] = []
        for template in pending(in: meeting.directory) {
            do {
                _ = try await runner.run(meeting: meeting, template: template, service: service)
                outcomes.append(Outcome(template: template.id, error: nil))
            } catch {
                outcomes.append(Outcome(template: template.id, error: AnalysisError.message(error)))
                if let stop = error as? AnalysisError,
                   [.noTranscript, .noSpeech, .foreignResults, .recordingRemoved].contains(stop) { break }
            }
        }
        return outcomes
    }
}
