import Foundation

package struct ModelSource {
    package let repo: String
    package let sha: String
    package let directory: String
    package let target: String
    package let paths: [String]

    package func remotePath(_ path: String) -> String { directory.isEmpty ? path : directory + "/" + path }
}

package enum ModelPackages {
    package static let whisperRepo = "argmaxinc/whisperkit-coreml"
    package static let whisperSHA = "0f63a7800b00dd0226abd051b906c246e1907482"
    package static let tokenizerSHA = "06f233fe06e710322aca913c1bc4249a0d71fce1"
    package static let fluidSHA = "df2625ac79a7ac6b65ad868fee6d80f320da4232"
    package static let fluidFolder = "speaker-diarization"
    package static let whisperFolders: [(ModelID, String)] = [
        (.turbo, "openai_whisper-large-v3-v20240930_626MB"),
        (.large, "openai_whisper-large-v3_947MB"),
    ]
    // Папки репозитория на момент встроенной версии whisperSHA: «новыми» считаются только те, что появились позже.
    package static let seenFolders: Set<String> = [
        "distil-whisper_distil-large-v3", "distil-whisper_distil-large-v3_594MB",
        "distil-whisper_distil-large-v3_turbo", "distil-whisper_distil-large-v3_turbo_600MB",
        "openai_whisper-base", "openai_whisper-base.en",
        "openai_whisper-large-v2", "openai_whisper-large-v2_949MB",
        "openai_whisper-large-v2_turbo", "openai_whisper-large-v2_turbo_955MB",
        "openai_whisper-large-v3", "openai_whisper-large-v3_947MB",
        "openai_whisper-large-v3_turbo", "openai_whisper-large-v3_turbo_954MB",
        "openai_whisper-large-v3-v20240930", "openai_whisper-large-v3-v20240930_547MB",
        "openai_whisper-large-v3-v20240930_626MB",
        "openai_whisper-large-v3-v20240930_turbo", "openai_whisper-large-v3-v20240930_turbo_632MB",
        "openai_whisper-medium", "openai_whisper-medium.en",
        "openai_whisper-small", "openai_whisper-small.en", "openai_whisper-small_216MB", "openai_whisper-small.en_217MB",
        "openai_whisper-tiny", "openai_whisper-tiny.en",
    ]
    private static let whisperPaths = bundles(["AudioEncoder", "MelSpectrogram", "TextDecoder"])
        + ["config.json", "generation_config.json"]

    private static func bundles(_ names: [String]) -> [String] {
        let paths = ["analytics/coremldata.bin", "coremldata.bin", "metadata.json", "model.mil", "weights/weight.bin"]
        return names.flatMap { name in paths.map { name + ".mlmodelc/" + $0 } }
    }

    package static func sha(_ value: String, length: Int = 40) -> Bool {
        value.utf8.count == length && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    package static func isNew(_ id: ModelID) -> Bool {
        id.rawValue.hasPrefix("openai_whisper-") && id.rawValue.count > "openai_whisper-".count &&
            !id.rawValue.lowercased().contains(".en") && !whisperFolders.contains { $0.1 == id.rawValue }
    }

    package static func bundled(_ id: ModelID) -> String? {
        if id == .diarizer { return fluidSHA }
        return whisperFolders.contains { $0.0 == id } ? whisperSHA + "-" + tokenizerSHA : nil
    }

    package static func version(_ id: ModelID, _ revision: String) -> ModelVersion? {
        if id == .diarizer {
            guard revision == fluidSHA else { return nil }
            return ModelVersion(engine: "FluidAudio", engineVersion: "0.18.7", id: id, revision: revision)
        }
        let parts = revision.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ sha(String($0)) }),
              bundled(id) != nil || isNew(id) else { return nil }
        return ModelVersion(engine: "WhisperKit", engineVersion: "1.1.1", id: id, revision: revision)
    }

    package static func sources(_ version: ModelVersion) -> [ModelSource] {
        if version.id == .diarizer {
            return [ModelSource(repo: "FluidInference/speaker-diarization-coreml", sha: fluidSHA, directory: "",
                target: fluidFolder, paths: bundles(["Segmentation", "FBank", "Embedding", "PldaRho"])
                    + ["plda-parameters.json", "LICENSE", "NOTICE.md"])]
        }
        let variant = whisperFolders.first { $0.0 == version.id }?.1 ?? version.id.rawValue
        return [
            ModelSource(repo: whisperRepo, sha: String(version.revision.prefix(40)), directory: variant,
                        target: "coreml", paths: whisperPaths),
            ModelSource(repo: "openai/whisper-large-v3", sha: String(version.revision.suffix(40)), directory: "",
                        target: "tokenizer", paths: ["config.json", "tokenizer.json", "tokenizer_config.json"]),
        ]
    }

    package static func badVersion() -> ProcessingIssue {
        ProcessingIssue("usage", "Укажите допустимое имя модели и точную версию из каталога.")
    }

    package static func installationVersion(_ id: ModelID, revision: String?) throws -> ModelVersion {
        guard let revision = revision ?? bundled(id), let version = version(id, revision) else {
            throw badVersion()
        }
        return version
    }
}
