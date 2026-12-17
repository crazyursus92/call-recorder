import Foundation
import LibraryKit
import LLMKit

public enum AnalysisError: Error, Equatable {
    case busy, noTranscript, noSpeech, foreignResults, recordingRemoved, emptyAnswer, saveFailed

    public var userMessage: String {
        switch self {
        case .busy: return "Уже идёт другой разбор. Дождитесь его окончания или отмените."
        case .noTranscript: return "Не удалось прочитать расшифровку. Расшифруйте запись заново."
        case .noSpeech: return "В расшифровке нет речи, разбирать нечего."
        case .foreignResults:
            return "Файл analysis.json этой записи создан другой версией приложения. Обновите приложение: файл не изменён."
        case .recordingRemoved: return "Запись удалили или перенесли во время разбора, результат не сохранён."
        case .emptyAnswer: return "Сервис вернул пустой ответ. Попробуйте ещё раз."
        case .saveFailed: return "Не удалось сохранить результат в папку записи. Проверьте место на диске и доступ к папке."
        }
    }

    /// Текст ошибки для окна.
    public static func message(_ error: Error) -> String {
        // Окно показывает простой текст: обратные кавычки вокруг команд не нужны.
        (error as? AnalysisError)?.userMessage ?? (error as? LLMError)?.userMessage.replacingOccurrences(of: "`", with: "")
            ?? "Не удалось выполнить разбор: \(error.localizedDescription)"
    }
}

/// Один разбор за раз: читает расшифровку, запускает провайдера, сохраняет результат.
public actor AnalysisRunner {
    private let makeProvider: @Sendable (AnalysisService) -> any LLMProvider
    private let temporaryRoot: URL
    private let timeout: TimeInterval
    private var isRunning = false

    public init(timeout: TimeInterval = 600, temporaryRoot: URL = FileManager.default.temporaryDirectory,
                makeProvider: @escaping @Sendable (AnalysisService) -> any LLMProvider = { $0.provider() }) {
        self.timeout = timeout
        self.temporaryRoot = temporaryRoot
        self.makeProvider = makeProvider
    }

    public func run(meeting: MeetingSummary, template: PromptTemplate, service: AnalysisService) async throws -> AnalysisRecord {
        guard !isRunning else { throw AnalysisError.busy }
        isRunning = true
        defer { isRunning = false }

        // Проверяем до запуска, чтобы не тратить подписку на результат, который некуда сохранить.
        try AnalysisStore.checkWritable(meeting.directory)
        guard let data = try? Data(contentsOf: meeting.directory.appendingPathComponent("transcript.json")),
              let transcript = try? TranscriptLoader.parse(data) else { throw AnalysisError.noTranscript }
        let presentation = TranscriptPresenter.present(transcript)
        guard presentation.lines.contains(where: { !$0.text.isEmpty }) else { throw AnalysisError.noSpeech }

        let work = temporaryRoot.appendingPathComponent("analysis-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: work) }
        let input = work.appendingPathComponent("transcript.txt")
        try AnalysisStore.writePrivate(Data(TranscriptExport.plain(presentation).utf8), to: input)

        var seen = Set<String>()
        let participants = presentation.lines.map(\.name).filter { seen.insert($0).inserted }.joined(separator: ", ")
        let prompt = template.renderForStdin(title: meeting.title, date: Self.date(meeting.startedAt), participants: participants)

        let result = try await makeProvider(service).run(prompt: prompt, input: input, timeout: timeout)
        try Task.checkCancellation()
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw AnalysisError.emptyAnswer }
        let record = AnalysisRecord(template: template.id, service: service.rawValue, model: result.model, createdAt: Date(),
                                    transcriptSHA256: AnalysisStore.fingerprint(data), text: text)
        try AnalysisStore.save(record, in: meeting.directory)
        return record
    }

    private static func date(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateFormat = "d MMMM yyyy, HH:mm"
        return formatter.string(from: date)
    }
}
