// swift-tools-version:5.9
// Тяжёлый ML-рантайм собирается отдельным пакетом в ProcessingRuntime.
import PackageDescription

let package = Package(
    name: "CallRecorder",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "CallRecorder", targets: ["CallRecorder"]),
        .executable(name: "callrec", targets: ["callrec"]),
        .executable(name: "callrec-mcp", targets: ["callrec-mcp"]),
        .executable(name: "updatectl", targets: ["updatectl"]),
        .library(name: "SpeakerRuntime", type: .dynamic, targets: ["SpeakerRuntime"]),
        .library(name: "ProcessKit", type: .static, targets: ["ProcessKit", "ModelInstallKit"]),
        // SwiftUI живёт только здесь: основной процесс его не линкует, окно «Библиотека» грузит dylib через dlopen.
        .library(name: "LibraryRuntime", type: .dynamic, targets: ["LibraryRuntime"]),
    ],
    targets: [
        .target(name: "CaptureKit", linkerSettings: [
            .linkedFramework("CoreAudio"), .linkedFramework("AudioToolbox"), .linkedFramework("AVFoundation"),
            .linkedFramework("CoreMedia"), .linkedFramework("ScreenCaptureKit"),
        ]),
        .target(name: "DetectKit", linkerSettings: [
            .linkedFramework("CoreAudio"), .linkedFramework("AppKit"), .linkedFramework("ApplicationServices"),
        ]),
        .target(name: "UploadKit", dependencies: ["ProcessingLock"], linkerSettings: [
            .linkedFramework("Security"), .linkedFramework("Network"),
        ]),
        .target(name: "SpeakerTimelineTypes"),
        .target(name: "SpeakerCore", dependencies: ["SpeakerTimelineTypes"]),
        .target(name: "SpeakerDebugStorage", dependencies: ["SpeakerCore"]),
        .target(name: "SpeakerRuntime", dependencies: ["SpeakerCore", "SpeakerDebugStorage"]),
        .target(name: "LLMKit"),
        .target(name: "ProcessingLock"),
        .target(name: "VoiceBank", linkerSettings: [.linkedLibrary("sqlite3")]),
        // Перенос встреч и людей из архива заметок Obsidian.
        .target(name: "NotesImport", dependencies: ["ProcessKit", "VoiceBank"]),
        .target(name: "ProcessKit", dependencies: ["ProcessingLock", "SpeakerTimelineTypes", "VoiceBank"]),
        // Загрузка, проверка и удаление моделей: только для ProcessingRuntime, в основной процесс не линкуется (иначе дубли классов).
        .target(name: "ModelInstallKit", dependencies: ["ProcessKit", "ProcessingLock"]),
        .target(name: "ProcessingScheduler", dependencies: ["ProcessKit"]),
        // Логика библиотеки встреч без UI и без зависимостей от ProcessKit (иначе дубли классов в основном процессе).
        .target(name: "MeetingSearch"),
        .target(name: "LibraryKit", dependencies: ["MeetingSearch"], linkerSettings: [.linkedFramework("AVFoundation"), .linkedFramework("CoreServices")]),
        // Разбор расшифровки через Claude Code или Codex: логика без UI. Основной процесс её не линкует.
        .target(name: "AnalysisKit", dependencies: ["LLMKit", "LibraryKit", "SettingsBridge"]),
        .target(name: "SettingsBridge"),
        .target(name: "LibraryRuntime", dependencies: ["LibraryKit", "AnalysisKit", "SettingsBridge"], linkerSettings: [
            .linkedFramework("SwiftUI"), .linkedFramework("AppKit"), .linkedFramework("AVFoundation"),
        ]),
        // API на 127.0.0.1 живёт в приложении; MCP — отдельная программа и ходит в этот API.
        .target(name: "APIKit", dependencies: ["MeetingSearch"], linkerSettings: [.linkedFramework("Network")]),
        .target(name: "MCPKit"),
        .target(name: "UpdateKit", linkerSettings: [.linkedFramework("Security")]),
        .executableTarget(name: "updatectl"),
        .executableTarget(name: "callrec-mcp", dependencies: ["MCPKit"]),
        .executableTarget(name: "CallRecorder", dependencies: [
            "APIKit", "CaptureKit", "DetectKit", "UploadKit", "SpeakerCore", "ProcessKit", "ProcessingLock", "ProcessingScheduler", "UpdateKit", "SettingsBridge", "VoiceBank", "NotesImport",
        ]),
        .executableTarget(name: "callrec", dependencies: ["CaptureKit", "DetectKit", "UploadKit", "SpeakerRuntime"]),
        .testTarget(name: "SpeakerCoreTests", dependencies: ["SpeakerCore", "SpeakerDebugStorage"]),
        .testTarget(name: "SpeakerRuntimeTests", dependencies: ["SpeakerRuntime", "SpeakerCore", "SpeakerDebugStorage"]),
        .testTarget(name: "UpdateKitTests", dependencies: ["UpdateKit"]),
        .testTarget(name: "CaptureKitTests", dependencies: ["CaptureKit"]),
        .testTarget(name: "DetectKitTests", dependencies: ["DetectKit"]),
        .testTarget(name: "UploadKitTests", dependencies: ["UploadKit", "ProcessingLock"]),
        .testTarget(name: "LLMKitTests", dependencies: ["LLMKit"]),
        .testTarget(name: "AnalysisKitTests", dependencies: ["AnalysisKit", "LLMKit", "LibraryKit"]),
        .testTarget(name: "VoiceBankTests", dependencies: ["VoiceBank"]),
        .testTarget(name: "NotesImportTests", dependencies: ["NotesImport", "ProcessKit", "VoiceBank"]),
        .testTarget(name: "ProcessKitTests", dependencies: ["ProcessKit", "ModelInstallKit", "ProcessingLock", "ProcessingScheduler", "SpeakerTimelineTypes", "VoiceBank"]),
        .testTarget(name: "LibraryKitTests", dependencies: ["LibraryKit"]),
        .testTarget(name: "APIKitTests", dependencies: ["APIKit", "MeetingSearch"]),
        .testTarget(name: "MeetingSearchTests", dependencies: ["MeetingSearch"]),
        .testTarget(name: "MCPKitTests", dependencies: ["MCPKit", "APIKit"]),
        .testTarget(name: "SettingsBridgeTests", dependencies: ["SettingsBridge"]),
        .testTarget(name: "CallRecorderTests", dependencies: ["CallRecorder", "SettingsBridge", "ProcessingLock", "SpeakerDebugStorage", "callrec-mcp"]),
    ]
)
