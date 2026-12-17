import Foundation
import VoiceBank

public struct VoiceHypothesis {
    public let match: VoiceSnapshot.Match
    public let cleanSeconds: Double
}

enum VoiceReconciliation {
    static func project(in directory: URL, snapshot: VoiceSnapshot) throws -> SpeakerOverrides {
        let url = directory.appendingPathComponent("speaker-overrides.json")
        let current = FileManager.default.fileExists(atPath: url.path)
            ? try ProcessingJSON.read(SpeakerOverrides.self, from: url) : SpeakerOverrides(overrides: [])
        guard current.schema == 1 else {
            throw ProcessingIssue("unsupported_schema", "Версия правок говорящих не поддерживается.")
        }
        var entries: [String: SpeakerOverrides.Correction] = [:]
        for correction in current.overrides {
            if let personId = correction.personId, let person = snapshot.person(personId) {
                entries[correction.speakerId] = .init(speakerId: correction.speakerId, name: person.name,
                                                     personId: person.personId, intervals: correction.intervals)
            } else {
                entries[correction.speakerId] = correction
            }
        }
        for correction in snapshot.corrections {
            let person = correction.personId.flatMap(snapshot.person)
            entries[correction.speakerId] = .init(speakerId: correction.speakerId, name: person?.name,
                personId: person?.personId, intervals: correction.intervals.map { SpeechInterval($0.startSec, $0.endSec) })
        }
        let result = SpeakerOverrides(overrides: entries.values.sorted { $0.speakerId < $1.speakerId })
        if result != current { try ProcessingJSON.writePrivate(result, to: url) }
        return result
    }
}
