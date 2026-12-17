import Foundation
import NaturalLanguage
import ProcessKit
import WhisperKit

// WhisperKit пытается скачать токенизатор после ошибки локальной загрузки.
// Передаём токенизатор явно и читаем только файлы установленного комплекта.
struct LocalWhisperTokenizer: WhisperTokenizer {
    private let tokenizer: TokenizerWrapper
    let specialTokens: SpecialTokens
    let allLanguageTokens: Set<Int>

    init(at folder: URL) async throws {
        let local = try await AutoTokenizerWrapper.from(modelFolder: folder)
        func token(_ value: String) throws -> Int {
            guard let id = local.convertTokenToId(value) else {
                throw ProcessingIssue("asr_tokenizer", "В комплекте Whisper отсутствует специальный токен.")
            }
            return id
        }
        let end = try token("<|endoftext|>")
        specialTokens = try SpecialTokens(endToken: end, englishToken: token("<|en|>"),
            noSpeechToken: token("<|nospeech|>"), noTimestampsToken: token("<|notimestamps|>"),
            specialTokenBegin: end, startOfPreviousToken: token("<|startofprev|>"),
            startOfTranscriptToken: token("<|startoftranscript|>"), timeTokenBegin: token("<|0.00|>"),
            transcribeToken: token("<|transcribe|>"), translateToken: token("<|translate|>"),
            whitespaceToken: local.encode(text: " ", addSpecialTokens: false).first ?? 220)
        tokenizer = local
        allLanguageTokens = Set(Constants.languageCodes.compactMap { local.convertTokenToId("<|\($0)|>") })
    }

    func encode(text: String) -> [Int] { tokenizer.encode(text: text) }
    func decode(tokens: [Int]) -> String {
        // Детектор WhisperKit ожидает исходный <|xx|> для выбранного токена языка.
        if tokens.count == 1, let id = tokens.first, allLanguageTokens.contains(id),
           let token = tokenizer.convertIdToToken(id) { return token }
        return tokenizer.decode(tokens: tokens)
    }
    func convertTokenToId(_ token: String) -> Int? { tokenizer.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { tokenizer.convertIdToToken(id) }

    func splitToWordTokens(tokenIds: [Int]) -> (words: [String], wordTokens: [[Int]]) {
        let speech = decode(tokens: tokenIds.filter { $0 < specialTokens.specialTokenBegin })
        let language = NLLanguageRecognizer.dominantLanguage(for: speech)
        let unspaced = [NLLanguage.simplifiedChinese, .traditionalChinese, .japanese, .thai, .lao, .burmese]
        var words: [String] = []
        var wordTokens: [[Int]] = []
        var fragment: [Int] = []
        var previousWasSpecial = false
        for id in tokenIds {
            fragment.append(id)
            let text = decode(tokens: fragment)
            let special = id >= specialTokens.specialTokenBegin
            guard special || !text.contains("\u{fffd}") else { continue }
            let punctuation = text.first?.isPunctuation == true
            if words.isEmpty || special || previousWasSpecial || text.first?.isWhitespace == true
                || punctuation || language.map(unspaced.contains) == true {
                words.append(text)
                wordTokens.append(fragment)
            } else {
                words[words.count - 1] += text
                wordTokens[wordTokens.count - 1] += fragment
            }
            fragment.removeAll(keepingCapacity: true)
            previousWasSpecial = special
        }
        if !fragment.isEmpty {
            words.append(decode(tokens: fragment))
            wordTokens.append(fragment)
        }
        return (words, wordTokens)
    }
}
