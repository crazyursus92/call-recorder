import Foundation

public enum TranscriptExport {
    /// Текст для буфера обмена и Markdown: опубликованный `transcript.md`, иначе собранный из JSON.
    public static func markdown(for meeting: MeetingSummary) -> String? {
        let md = meeting.directory.appendingPathComponent("transcript.md")
        if let s = try? String(contentsOf: md, encoding: .utf8), !s.isEmpty { return s }
        guard let t = try? TranscriptLoader.load(meeting.directory.appendingPathComponent("transcript.json")) else { return nil }
        return build(TranscriptPresenter.present(t))
    }

    /// Простой текст без разметки: `[0:05] Имя: реплика`.
    public static func plain(_ p: TranscriptPresentation) -> String {
        p.lines.map { "[\(Formatting.clock($0.start))] \($0.name): \($0.text)" }.joined(separator: "\n")
    }

    static func build(_ p: TranscriptPresentation) -> String {
        if p.lines.isEmpty { return "# Расшифровка\n\nРечь не распознана.\n" }
        return "# Расшифровка\n\n" + p.lines.map { "[\(Formatting.clock($0.start))] **\($0.name)** (\($0.track)): \($0.text)" }
            .joined(separator: "\n\n") + "\n"
    }

    public static func suggestedFileName(_ m: MeetingSummary) -> String {
        let bad = CharacterSet(charactersIn: "/\\:?*\"<>|").union(.controlCharacters)
        let safe = m.title.components(separatedBy: bad).joined(separator: "-").trimmingCharacters(in: .whitespaces)
        return (safe.isEmpty ? m.id : safe) + ".md"
    }
}
