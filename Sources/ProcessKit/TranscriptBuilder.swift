import Foundation
import SpeakerTimelineTypes
import VoiceBank

public enum TranscriptBuilder {
    public static func voiced(_ intervals: [SpeechInterval], inside span: SpeechInterval) -> Double {
        var lower = 0, upper = intervals.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if intervals[middle].endSec <= span.startSec { lower = middle + 1 } else { upper = middle }
        }
        var duration = 0.0
        while lower < intervals.count, intervals[lower].startSec < span.endSec {
            duration += intervals[lower].overlap(span)
            lower += 1
        }
        return duration
    }

    public static func merge(_ intervals: [SpeechInterval]) -> [SpeechInterval] {
        var merged: [SpeechInterval] = []
        for interval in intervals.filter(\.isValid).sorted(by: { $0.startSec < $1.startSec }) {
            if let last = merged.last, interval.startSec <= last.endSec {
                merged[merged.count - 1].endSec = max(last.endSec, interval.endSec)
            } else {
                merged.append(interval)
            }
        }
        return merged
    }

    public static func filter(_ input: TrackTranscript) -> TrackTranscript {
        var input = input
        input.speech = merge(input.speech)
        let artifactPrefixes = ["продолжение следует", "спасибо за просмотр", "субтитры сделал", "thanks for watching",
                                "to be continued", "thank you for watching", "subtitles by"]
        let candidates = input.segments.compactMap { segment -> FilterCandidate? in
            let text = normalized(segment.text)
            guard !text.isEmpty, segment.interval.isValid else { return nil }
            let speech = voiced(input.speech, inside: segment.interval)
            let knownArtifact = artifactPrefixes.contains { text == $0 || text.hasPrefix($0 + " ") }
            let threshold = knownArtifact ? segment.interval.duration * 0.6 : min(0.08, segment.interval.duration * 0.1)
            guard speech >= threshold else { return nil }
            let words = text.split(separator: " ")
            let letters = words.reduce(0) { $0 + $1.count }
            // Запас на погрешность меток Whisper и короткие ответы вроде «да» и «угу».
            let minimumSpeech = max(Double(max(0, letters - 3)) / 40, Double(words.count - 1) / 10)
            return FilterCandidate(segment: segment, knownArtifact: knownArtifact,
                                   coverage: speech / segment.interval.duration, minimumSpeech: minimumSpeech)
        }
        input.segments = candidates.enumerated().compactMap { index, candidate in
            guard candidate.needsUnoccupiedSpeech else { return candidate.segment }
            let span = candidate.segment.interval
            // Слова соседней реплики не подтверждают ещё одну фразу на том же звуке.
            let occupied = candidates.enumerated().flatMap { otherIndex, other -> [SpeechInterval] in
                guard otherIndex != index, span.overlap(other.segment.interval) > 0,
                      other.minimumSpeech <= other.segment.interval.duration else { return [] }
                if other.needsUnoccupiedSpeech, candidate.minimumSpeech <= span.duration,
                   (other.coverage, -otherIndex) <= (candidate.coverage, -index) { return [] }
                return other.segment.words.compactMap { word in
                    span.overlap(word.interval) > 0 && !normalized(word.text).isEmpty ? word.interval : nil
                }
            }
            let available = subtract([span], removing: merge(occupied)).reduce(0.0) {
                $0 + voiced(input.speech, inside: $1)
            }
            let required = max(candidate.minimumSpeech, candidate.knownArtifact ? span.duration * 0.6 : 0)
            return available >= required ? candidate.segment : nil
        }
        return input
    }

    public static func build(mic rawMic: TrackTranscript, system rawSystem: TrackTranscript, clusters: [TranscriptSpeaker],
                             screen: [SpeakerSample], ownerName: String?, overrides: SpeakerOverrides,
                             voiceHypotheses: [String: VoiceHypothesis] = [:]) -> Transcript {
        let mic = filter(rawMic), system = filter(rawSystem)
        let micSegments = sorted(mic.segments)
        let systemSegments = sorted(system.segments)
        let removed = echoes(mic: micSegments, system: systemSegments)
        var merged: [TranscriptSegment] = micSegments.indices.compactMap { index in
            guard !removed.contains(index) else { return nil }
            var segment = micSegments[index]
            segment.speakerId = "owner"
            return segment
        }
        let ownerSpeech = subtract(mic.speech, removing: merge(removed.map { micSegments[$0].interval }))
        let owner = TranscriptSpeaker(id: "owner", track: .mic, name: ownerName, source: .owner, intervals: ownerSpeech)
        let assigned = assignNames(clusters, screen: screen, ownerName: ownerName, overrides: overrides,
                                   hypotheses: voiceHypotheses)
        merged += systemSegments.flatMap { split($0, among: assigned) }
        let durationByTrack = merged.reduce(into: [Track: Double]()) { durations, segment in
            durations[segment.track, default: 0] += segment.interval.duration
        }
        let language = [(system.language, durationByTrack[.system, default: 0]),
                        (mic.language, durationByTrack[.mic, default: 0])]
            .filter { $0.0 != "und" && $0.1 > 0 }
            .max(by: { $0.1 < $1.1 })?.0 ?? "und"
        return Transcript(language: language, segments: sorted(merged), speakers: [owner] + assigned)
    }

    private static func sorted(_ segments: [TranscriptSegment]) -> [TranscriptSegment] {
        segments.sorted { ($0.startSec, $0.track.rawValue, $0.endSec, $0.id) < ($1.startSec, $1.track.rawValue, $1.endSec, $1.id) }
    }

    private static func normalized(_ text: String) -> String {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    private struct FilterCandidate {
        let segment: TranscriptSegment
        let knownArtifact: Bool
        let coverage: Double
        let minimumSpeech: Double

        var needsUnoccupiedSpeech: Bool {
            knownArtifact || minimumSpeech > segment.interval.duration * 0.65
        }
    }

    private struct EchoWord {
        let text: String
        let span: SpeechInterval
        let wordsInSegment: Int
        let measured: Bool
    }

    private static func echoWords(_ segment: TranscriptSegment) -> [EchoWord] {
        let text = normalized(segment.text).split(separator: " ").map(String.init)
        let timed = segment.words.flatMap { word in
            normalized(word.text).split(separator: " ").map {
                EchoWord(text: String($0), span: word.interval, wordsInSegment: text.count, measured: true)
            }
        }
        if !timed.isEmpty, timed.map(\.text) == text { return timed }
        guard !text.isEmpty else { return [] }
        // Прежние чекпойнты тоже могут содержать сегменты без слов.
        let step = segment.interval.duration / Double(text.count)
        return text.enumerated().map { index, token in
            let start = segment.startSec + Double(index) * step
            return EchoWord(text: token, span: .init(start, start + step), wordsInSegment: text.count, measured: false)
        }
    }

    private static func echoes(mic: [TranscriptSegment], system: [TranscriptSegment]) -> Set<Int> {
        let timeline = system.flatMap(echoWords).sorted { $0.span.startSec < $1.span.startSec }
        var end = 0.0
        let prefixEnds = timeline.map {
            end = max(end, $0.span.endSec)
            return end
        }
        let ownerAnswers: Set<String> = ["да", "нет", "согласен", "согласна", "понял", "поняла",
                                         "хорошо", "верно", "спасибо", "конечно", "ага"]
        var result = Set<Int>()
        for (index, segment) in mic.enumerated() {
            let words = echoWords(segment)
            guard !words.isEmpty, words.count > 2 || !words.allSatisfy({ ownerAnswers.contains($0.text) }) else { continue }
            let margin = 0.35
            var lower = 0, upper = prefixEnds.count
            while lower < upper {
                let middle = (lower + upper) / 2
                if prefixEnds[middle] < segment.startSec - margin { lower = middle + 1 } else { upper = middle }
            }
            let window = timeline[lower...].prefix { $0.span.startSec <= segment.endSec + margin }
            if words.count == 1, let word = words.first {
                // Одиночный фрагмент эха должен совпасть со словом внутри более длинной системной реплики.
                if word.text.count >= 7, word.measured, window.contains(where: {
                    $0.measured && $0.wordsInSegment >= 3 && word.text == $0.text
                        && word.span.overlap($0.span) >= word.span.duration * 0.7
                }) {
                    result.insert(index)
                }
                continue
            }
            var cursor = window.startIndex
            var matches = 0
            var matchedFirst = false
            var matchedLast = false
            for (position, word) in words.enumerated() {
                let wordMiddle = (word.span.startSec + word.span.endSec) / 2
                let match = window[cursor...].indices.first { candidate in
                    let other = timeline[candidate]
                    let otherMiddle = (other.span.startSec + other.span.endSec) / 2
                    guard abs(wordMiddle - otherMiddle) <= margin || word.span.overlap(other.span) > 0 else { return false }
                    return similarWords(word.text, other.text)
                }
                if let match {
                    cursor = match + 1
                    matches += 1
                    matchedFirst = matchedFirst || position == 0
                    matchedLast = position == words.count - 1
                }
            }
            if matchedFirst, matchedLast, Double(matches) >= 0.9 * Double(words.count) {
                result.insert(index)
            }
        }
        return result
    }

    private static func similarWords(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        let a = Array(lhs), b = Array(rhs)
        guard min(a.count, b.count) >= 5, abs(a.count - b.count) <= 1, a.prefix(3) == b.prefix(3) else { return false }
        let first = zip(a, b).prefix { $0 == $1 }.count
        let suffixA = a.dropFirst(first), suffixB = b.dropFirst(first)
        if a.count == b.count { return suffixA.dropFirst().elementsEqual(suffixB.dropFirst()) }
        if a.count > b.count { return suffixA.dropFirst().elementsEqual(suffixB) }
        return suffixA.elementsEqual(suffixB.dropFirst())
    }

    private static func subtract(_ intervals: [SpeechInterval], removing cuts: [SpeechInterval]) -> [SpeechInterval] {
        var result: [SpeechInterval] = []
        var first = 0
        for span in intervals {
            while first < cuts.count, cuts[first].endSec <= span.startSec { first += 1 }
            var start = span.startSec
            for cut in cuts[first...] {
                if cut.startSec >= span.endSec { break }
                if cut.startSec > start { result.append(.init(start, cut.startSec)) }
                start = max(start, cut.endSec)
            }
            if start < span.endSec { result.append(.init(start, span.endSec)) }
        }
        return result
    }

    private struct ScreenVote {
        var index: Int
        var name: String
        var confidence: Double
        var coverage: Double
    }

    private static func assignNames(_ input: [TranscriptSpeaker], screen: [SpeakerSample], ownerName: String?,
                                    overrides: SpeakerOverrides, hypotheses: [String: VoiceHypothesis]) -> [TranscriptSpeaker] {
        var clusters = input.sorted {
            ($0.intervals.first?.startSec ?? 0, $0.id) < ($1.intervals.first?.startSec ?? 0, $1.id)
        }
        let samples = screen.filter { $0.t.isFinite && $0.t >= 0 }.sorted { $0.t < $1.t }
        var corrections: [String: SpeakerOverrides.Correction] = [:]
        for correction in overrides.overrides { corrections[correction.speakerId] = correction }
        var used = Set<String>()
        let voice = resolveVoice(clusters, corrections: corrections, hypotheses: hypotheses)
        var votes: [ScreenVote] = []
        let ownerKey = ownerName.map(normalized)
        for index in clusters.indices {
            if let correction = corrections[clusters[index].id] {
                clusters[index].name = correction.name
                clusters[index].source = correction.name == nil ? nil : .manual
                clusters[index].personId = correction.name == nil ? nil : correction.personId
                if let name = correction.name { used.insert(normalized(name)) }
                continue
            }
            if let match = voice.matches[index] {
                clusters[index].name = match.person.name
                clusters[index].personId = match.person.personId
                clusters[index].source = .voiceBank
                clusters[index].confidence = match.score
                clusters[index].coverage = match.coverage
                used.insert(normalized(match.person.name))
                continue
            }
            if voice.ambiguous.contains(index) { continue }
            let intervals = clusters[index].intervals
            let duration = intervals.reduce(0) { $0 + $1.duration }
            guard duration > 0 else { continue }
            var tally: [String: Double] = [:]
            var spellings: [String: String] = [:]
            var covered = 0.0
            let start = intervals.first?.startSec ?? 0
            let end = intervals.last?.endSec ?? 0
            for (position, sample) in samples.enumerated() {
                if sample.t >= end { break }
                guard sample.t + 10 > start, sample.valid, sample.how == "border", sample.conf >= 0.5,
                      let name = sample.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { continue }
                let key = normalized(name)
                guard !key.isEmpty, key != ownerKey else { continue }
                let next = position + 1 < samples.count ? samples[position + 1].t : sample.t + 10
                let overlap = voiced(intervals, inside: .init(sample.t, min(sample.t + 10, next)))
                tally[key, default: 0] += overlap * sample.conf
                spellings[key] = spellings[key] ?? name
                covered += overlap
            }
            let total = tally.values.reduce(0, +)
            guard total > 0, let best = tally.sorted(by: { (-$0.value, $0.key) < (-$1.value, $1.key) }).first,
                  let name = spellings[best.key] else { continue }
            let confidence = best.value / total, coverage = min(1, covered / duration)
            if confidence >= 0.65, coverage >= 0.25 {
                votes.append(ScreenVote(index: index, name: name, confidence: confidence, coverage: coverage))
            }
        }
        for vote in votes.sorted(by: { (-$0.coverage * $0.confidence, $0.index) < (-$1.coverage * $1.confidence, $1.index) }) {
            guard used.insert(normalized(vote.name)).inserted else { continue }
            clusters[vote.index].name = vote.name
            clusters[vote.index].source = .screen
            clusters[vote.index].confidence = vote.confidence
            clusters[vote.index].coverage = vote.coverage
        }
        return clusters
    }

    private struct VoiceVote {
        let person: VoicePerson
        let score: Double
        let coverage: Double
    }

    private static func resolveVoice(_ clusters: [TranscriptSpeaker], corrections: [String: SpeakerOverrides.Correction],
                                    hypotheses: [String: VoiceHypothesis]) -> (matches: [Int: VoiceVote], ambiguous: Set<Int>) {
        var candidates: [Int: VoiceVote] = [:]
        var ambiguous = Set<Int>()
        for (index, cluster) in clusters.enumerated() {
            guard corrections[cluster.id] == nil, let hypothesis = hypotheses[cluster.id] else { continue }
            switch hypothesis.match {
            case .none: break
            case .ambiguous: ambiguous.insert(index)
            case .person(let person, let score):
                let duration = cluster.intervals.reduce(0) { $0 + $1.duration }
                guard duration > 0 else { continue }
                candidates[index] = VoiceVote(person: person, score: score, coverage: min(1, hypothesis.cleanSeconds / duration))
            }
        }
        let overlaps: (Int, Int) -> Bool = { lhs, rhs in
            clusters[lhs].intervals.contains { voiced(clusters[rhs].intervals, inside: $0) > 0 }
        }
        let eligible = candidates.filter { index, candidate in
            !clusters.indices.contains { other in
                other != index && corrections[clusters[other].id]?.personId == candidate.person.personId && overlaps(index, other)
            }
        }
        var matches: [Int: VoiceVote] = [:]
        for (index, candidate) in candidates {
            let contested = eligible.contains { other, vote in
                other != index && vote.person.personId == candidate.person.personId && overlaps(index, other)
                    && candidate.score - vote.score < VoiceSnapshot.minimumMargin
            }
            if eligible[index] == nil || contested {
                ambiguous.insert(index)
            } else {
                matches[index] = candidate
            }
        }
        return (matches, ambiguous)
    }

    private static func bestSpeaker(_ interval: SpeechInterval, among speakers: [TranscriptSpeaker]) -> String? {
        var best: String?
        var overlap = 0.0
        for speaker in speakers {
            let candidate = voiced(speaker.intervals, inside: interval)
            if candidate > overlap || (candidate > 0 && candidate == overlap && speaker.id < (best ?? "")) {
                overlap = candidate
                best = speaker.id
            }
        }
        return best
    }

    private struct WordGroup {
        var speaker: String?
        var words: [TranscriptWord]
    }

    private static func split(_ original: TranscriptSegment, among speakers: [TranscriptSpeaker]) -> [TranscriptSegment] {
        guard !original.words.isEmpty else {
            var segment = original
            segment.speakerId = bestSpeaker(segment.interval, among: speakers)
            return [segment]
        }
        var groups: [WordGroup] = []
        for word in original.words {
            let speaker = bestSpeaker(word.interval, among: speakers)
            if let last = groups.last, last.speaker == speaker {
                groups[groups.count - 1].words.append(word)
            } else {
                groups.append(WordGroup(speaker: speaker, words: [word]))
            }
        }
        // Пауза диаризации внутри фразы не образует самостоятельную реплику.
        for index in groups.indices where groups[index].speaker == nil {
            let previous = index > 0 ? groups[index - 1] : nil
            let next = index + 1 < groups.count ? groups[index + 1] : nil
            if let previous, let next {
                let distanceLeft = groups[index].words[0].startSec - (previous.words.last?.endSec ?? 0)
                let distanceRight = next.words[0].startSec - (groups[index].words.last?.endSec ?? 0)
                groups[index].speaker = distanceLeft <= distanceRight ? previous.speaker : next.speaker
            } else {
                groups[index].speaker = previous?.speaker ?? next?.speaker
            }
        }
        var joined: [WordGroup] = []
        for group in groups {
            if let last = joined.last, last.speaker == group.speaker {
                joined[joined.count - 1].words += group.words
            } else {
                joined.append(group)
            }
        }
        groups = joined
        var index = 1
        while index + 1 < groups.count {
            let words = groups[index].words
            if groups[index - 1].speaker == groups[index + 1].speaker,
               let first = words.first, let last = words.last, last.endSec - first.startSec < 0.6 {
                groups[index - 1].words += words + groups[index + 1].words
                groups.removeSubrange(index...(index + 1))
                index = max(1, index - 1)
            } else {
                index += 1
            }
        }
        if groups.count == 1 {
            var segment = original
            segment.speakerId = groups[0].speaker
            return [segment]
        }
        return groups.enumerated().map { index, group in
            let words = group.words
            let text = words.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
            return TranscriptSegment(id: "\(original.id)~\(index + 1)", start: words[0].startSec,
                                     end: words.map(\.endSec).max() ?? original.endSec, track: .system,
                                     speakerId: group.speaker, text: text, words: words, confidence: original.confidence)
        }
    }

    public static func markdown(_ transcript: Transcript) -> String {
        let system = transcript.speakers.filter { $0.track == .system }.sorted {
            ($0.intervals.first?.startSec ?? 0, $0.id) < ($1.intervals.first?.startSec ?? 0, $1.id)
        }
        var names = ["owner": transcript.speakers.first { $0.id == "owner" }?.name ?? "Я"]
        for (index, speaker) in system.enumerated() { names[speaker.id] = speaker.name ?? "Собеседник \(index + 1)" }
        var paragraphs = ["# Расшифровка"]
        if transcript.segments.isEmpty { paragraphs.append("Речь не распознана.") }
        for segment in transcript.segments {
            let limit = Double(Int.max / 2)
            let milliseconds = Int(min(limit, max(0, segment.startSec * 1000)).rounded(.down))
            let timestamp = String(format: "%02d:%02d:%02d.%03d", Int32(clamping: milliseconds / 3_600_000),
                                   milliseconds / 60_000 % 60, milliseconds / 1000 % 60, milliseconds % 1000)
            let name = segment.speakerId.flatMap { names[$0] } ?? (segment.track == .mic ? "Я" : "Собеседник")
            paragraphs.append("[\(timestamp)] **\(escaped(name))** (\(segment.track.rawValue)): \(escaped(segment.text))")
        }
        return paragraphs.joined(separator: "\n\n") + "\n"
    }

    private static func escaped(_ text: String) -> String {
        let oneLine = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return oneLine.map { character in
            switch character {
            case "&": return "&amp;"
            case "<": return "&lt;"
            case ">": return "&gt;"
            case "\\", "`", "*", "_", "[", "]", "~": return "\\" + String(character)
            default: return String(character)
            }
        }.joined()
    }
}
