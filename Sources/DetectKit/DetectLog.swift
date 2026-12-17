import os

enum DetectLog {
    private static let logger = Logger(subsystem: "org.aozhiganov.callrecorder", category: "detect")

    static func info(_ message: String) { logger.info("\(message, privacy: .public)") }

    static func describe(_ clients: [MicClient]) -> String {
        clients.map { "\($0.appBundleID) pid=\($0.pid) name=\($0.appName) process=\($0.processBundleID)" }
            .joined(separator: "; ")
    }
}
