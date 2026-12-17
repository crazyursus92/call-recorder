import Foundation
import XCTest
@testable import ProcessingRuntime

final class WhisperLanguageTests: XCTestCase {
    func testUsesDetectedTokenInsteadOfDefaultEnglishResult() {
        XCTAssertEqual(WhisperLanguage.detected(from: ["ru": -0.07, "en": -5]), "ru")
        XCTAssertEqual(WhisperLanguage.detected(from: ["en": -0.12]), "en")
        XCTAssertNil(WhisperLanguage.detected(from: ["": 0, "ru": -.infinity]))
    }

    func testUsesConfidentTranscribedLanguageWhenSDKDefaultsToEnglish() {
        let russian = "Добрый день, коллеги. Давайте начнем с отчета по продажам за ноябрь. Я подготовил цифры, сейчас расскажу."
        let english = "Good morning everyone. Let's start with the November sales report and discuss the updated inventory figures."
        XCTAssertEqual(WhisperLanguage.result(acoustic: "en", text: russian), "ru")
        XCTAssertEqual(WhisperLanguage.result(acoustic: nil, text: russian), "ru")
        XCTAssertEqual(WhisperLanguage.result(acoustic: "en", text: english), "en")
        XCTAssertEqual(WhisperLanguage.result(acoustic: nil, text: "Да."), "und")
    }

    func testLanguageProbeIncludesSpeechBeyondTheFirstSDKWindow() {
        let rate = 16_000
        var samples = [Float](repeating: 0, count: 60 * rate)
        samples.replaceSubrange((45 * rate)..<(47 * rate), with: repeatElement(0.25, count: 2 * rate))
        let result = WhisperLanguage.sample(in: samples, speech: [.init(145, 147)], offset: 100)
        XCTAssertEqual(result.count, 24 * rate)
        XCTAssertEqual(result.filter { $0 == 0.25 }.count, 2 * rate)
        XCTAssertTrue(WhisperLanguage.sample(in: samples, speech: [], offset: 100).isEmpty)
    }

    func testTokenizerReturnsRawLanguageTokens() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("whisper-token-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let special = ["<|endoftext|>", "<|startoftranscript|>", "<|en|>", "<|ru|>", "<|nospeech|>",
                       "<|notimestamps|>", "<|startofprev|>", "<|0.00|>", "<|translate|>", "<|transcribe|>"]
        let added = special.enumerated().map { index, text in
            ["id": index + 10, "content": text, "single_word": false, "lstrip": false,
             "rstrip": false, "normalized": false, "special": true] as [String: Any]
        }
        let tokenizer: [String: Any] = [
            "model": ["type": "BPE", "vocab": ["a": 0, "Ġ": 1], "merges": []] as [String: Any],
            "added_tokens": added,
            "decoder": ["type": "ByteLevel"],
        ]
        for (name, value) in [("tokenizer", tokenizer), ("tokenizer_config", ["tokenizer_class": "WhisperTokenizer"]),
                              ("config", ["model_type": "whisper"])] {
            try JSONSerialization.data(withJSONObject: value).write(to: directory.appendingPathComponent(name + ".json"))
        }
        let local = try await LocalWhisperTokenizer(at: directory)
        let ru = try XCTUnwrap(local.convertTokenToId("<|ru|>"))
        XCTAssertTrue(local.allLanguageTokens.contains(ru))
        XCTAssertEqual(local.decode(tokens: [ru]), "<|ru|>")
        XCTAssertEqual(local.decode(tokens: [0]), "a")
    }
}
