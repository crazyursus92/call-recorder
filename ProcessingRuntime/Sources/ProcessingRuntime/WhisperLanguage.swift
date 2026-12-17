import Foundation
import NaturalLanguage
import ProcessKit
import WhisperKit

enum WhisperLanguage {
    static func sample(in samples: [Float], speech: [SpeechInterval], offset: Double) -> [Float] {
        // Отдельный вход детектора начинается рядом с хорошо озвученным участком.
        guard let strongest = speech.max(by: { $0.endSec - $0.startSec < $1.endSec - $1.startSec }) else { return [] }
        let rate = Double(WhisperKit.sampleRate)
        let midpoint = (strongest.startSec + strongest.endSec) / 2 - offset
        let capacity = 24 * WhisperKit.sampleRate
        let first = min(max(0, samples.count - capacity), Int(max(0, midpoint - 8) * rate))
        return Array(samples[first..<min(first + capacity, samples.count)])
    }

    static func detected(from logProbabilities: [String: Float]) -> String? {
        logProbabilities.filter { Constants.languageCodes.contains($0.key) && $0.value.isFinite }
            .sorted { (-$0.value, $0.key) < (-$1.value, $1.key) }.first?.key
    }

    static func result(acoustic: String?, text: String) -> String {
        // При сильном расхождении проверяем английский результат по самим словам.
        if acoustic == nil || acoustic == "en" {
            let excerpt = String(text.prefix(1_200))
            if excerpt.filter(\.isLetter).count >= 40 {
                let recognizer = NLLanguageRecognizer()
                recognizer.processString(excerpt)
                let hypotheses = recognizer.languageHypotheses(withMaximum: 2)
                    .sorted { $0.value > $1.value }
                if let (language, confidence) = hypotheses.first, confidence >= 0.75,
                   confidence - (hypotheses.dropFirst().first?.value ?? 0) >= 0.2 {
                    return language.rawValue
                }
            }
        }
        return acoustic ?? "und"
    }
}
