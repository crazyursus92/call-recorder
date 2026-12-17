import Foundation
import MCPKit

setvbuf(stdout, nil, _IOLBF, 0)
let home = ProcessInfo.processInfo.environment["CALLRECORDER_HOME"].flatMap { $0.isEmpty ? nil : $0 }
let root = home.map { URL(fileURLWithPath: $0, isDirectory: true) }
    ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("CallRecorder", isDirectory: true)
let server = MCPServer(root: root)
let output = NSLock()
@Sendable func answer(_ line: String) async {
    guard let reply = await server.handle(line: line) else { return }
    output.withLock { print(reply) }
}
// Команды идут по порядку. Долгое скачивание — отдельно, чтобы программа отвечала на ping.
var downloads: [Task<Void, Never>] = []
while let line = readLine() {
    if line.contains("save_recording_file") { downloads.append(Task.detached { await answer(line) }) }
    else { await answer(line) }
}
for task in downloads { await task.value }
