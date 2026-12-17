import Foundation

/// Markdown из ответа модели недоверенный: остаётся только оформление текста. Ссылки и картинки
/// не открываются и не загружаются — адрес показывается обычным текстом.
public enum AnalysisMarkdown {
    public static func render(_ text: String) -> AttributedString {
        var out = AttributedString()
        var first = true
        for raw in text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false) {
            var line = String(raw)
            if line.hasPrefix("```") { continue }
            var heading = false
            let indent = String(line.prefix { $0 == " " || $0 == "\t" })
            let body = line.dropFirst(indent.count)
            if let mark = body.range(of: "^#{1,6} +", options: .regularExpression) {
                line = String(body[mark.upperBound...])
                heading = true
            } else if let mark = body.range(of: "^[-*+] +", options: .regularExpression) {
                line = indent + "•  " + body[mark.upperBound...]
            }
            var part = inline(line)
            if heading { part.inlinePresentationIntent = .stronglyEmphasized }
            if !first { out += AttributedString("\n") }
            out += part
            first = false
        }
        return out
    }

    private static func inline(_ line: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard let parsed = try? AttributedString(markdown: line, options: options) else { return AttributedString(line) }
        var out = AttributedString()
        for run in parsed.runs {
            var piece = AttributedString(parsed[run.range])
            let target = run.link ?? run.imageURL
            piece.link = nil
            piece.imageURL = nil
            out += piece
            if let target, !String(piece.characters).contains(target.absoluteString) {
                out += AttributedString(" (\(target.absoluteString))")
            }
        }
        return out
    }
}
