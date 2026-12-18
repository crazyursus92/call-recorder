import Darwin
import Foundation
import os
import ProcessKit

enum VoiceCLI {
    static func run(arguments: [String]) -> Never {
        let root = AppSettings.dataRoot
        let ownerName = ProcessingPreferences.ownerName
        Task.detached(priority: .utility) {
            var input = Data()
            if arguments.count == 1 {
                do {
                    while input.count <= VoiceCommand.maxRequestBytes {
                        let limit = min(16_384, VoiceCommand.maxRequestBytes + 1 - input.count)
                        guard let chunk = try FileHandle.standardInput.read(upToCount: limit), !chunk.isEmpty else { break }
                        input.append(chunk)
                    }
                } catch { input = Data() }
            }
            let folders = [AppSettings.recordingsFolder()] + (AppSettings.previousRecordingsFolder().map { [$0] } ?? [])
            let result = await VoiceCommand(root: root, ownerName: ownerName, recordingFolders: folders).run(input)
            if result.code == 0, VoiceCommand.changesPeople(input) { ExtrasNotice.post() }
            var response = result.response
            response.append(0x0a)
            try? FileHandle.standardOutput.write(contentsOf: response)
            exit(result.code)
        }
        dispatchMain()
    }

    static func shouldProcessLocally(_ arguments: [String]) -> Bool {
        guard arguments.first == "--process", arguments.count >= 4 else { return false }
        for index in stride(from: 2, to: arguments.count - 1, by: 2) where arguments[index] == "--from-stage" {
            return arguments[index + 1] == "identify" || arguments[index + 1] == "export"
        }
        return false
    }

    static func processLocally(arguments: [String]) -> Never {
        let invocation = ProcessingInvocation(arguments: arguments, root: AppSettings.dataRoot,
                                              ownerName: ProcessingPreferences.ownerName)
        let stopped = OSAllocatedUnfairLock<ProcessingStop?>(initialState: nil)
        let sources = [(SIGINT, ProcessingStop.cancel), (SIGTERM, ProcessingStop.pause)].map { number, reason in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global(qos: .utility))
            source.setEventHandler { stopped.withLock { if $0 == nil { $0 = reason } } }
            source.resume()
            return source
        }
        Task.detached(priority: .utility) {
            defer { sources.forEach { $0.cancel() } }
            let command = ProcessingCommand(check: {
                if let reason = stopped.withLock({ $0 }) { throw reason }
            }, emit: { event in
                guard var data = try? ProcessingJSON.encode(event) else { return }
                data.append(0x0a)
                try? FileHandle.standardOutput.write(contentsOf: data)
            })
            let code = await command.run(invocation)
            if code == 0 { ExtrasNotice.post() }
            exit(code)
        }
        dispatchMain()
    }
}
