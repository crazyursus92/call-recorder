import Foundation
@testable import LibraryKit

enum Fixtures {
    static func tempDir() -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("lib-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    static func id(_ n: Int) -> String {   // 20260101-100000-aaaa … с возрастающим временем
        String(format: "202601%02d-%02d%02d00-a%03d", 1 + n / 1440 % 28, n / 60 % 24, n % 60, n % 1000)
    }

    @discardableResult
    static func recording(in root: URL, id: String, title: String? = "Планёрка", app: String = "us.zoom.xos",
                          appName: String = "Zoom", duration: Double = 90, finalized: Bool = true, audio: Bool = true,
                          meta: Bool = true, split: [String: String]? = nil, processing: String? = nil,
                          transcript: String? = nil) -> URL {
        let dir = root.appendingPathComponent(id, isDirectory: true)
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func write(_ name: String, _ s: String) { try! s.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        write("capture.json", #"{"status":"\#(finalized ? "finalized" : "recording")","started_at":"2026-12-16T12:00:00+03:00","ended_at":null,"sample_rate":48000,"frames":\#(Int(duration * 48000))}"#)
        if audio { write("mic.m4a", "x"); write("system.m4a", "x") }
        if meta {
            var extra = ""
            if let split { extra = ",\"split\":{" + split.map { "\"\($0.key)\":\"\($0.value)\"" }.joined(separator: ",") + "}" }
            let t = title.map { "\"\($0)\"" } ?? "null"
            write("meta.json", #"{"schema":1,"recording_id":"\#(id)","started_at":"2026-12-16T12:00:00+03:00","ended_at":"2026-12-16T12:01:30+03:00","duration_sec":\#(Int(duration)),"app":"\#(app)","app_name":"\#(appName)","window_title":\#(t)\#(extra)}"#)
        }
        if let processing { write("processing.json", processing) }
        if let transcript { write("transcript.json", transcript) }
        return dir
    }

    static func stages(_ statuses: [String: String], schema: Int = 1, asr: String = "large-v3-turbo",
                       errors: [String: (String, String)] = [:]) -> String {
        let names = ["transcribe-mic", "transcribe-system", "diarize", "identify", "export", "llm"]
        let body = names.map { n -> String in
            let st = statuses[n] ?? (n == "llm" ? "disabled" : "pending")
            let err = errors[n].map { #"{"code":"\#($0.0)","message":"\#($0.1)"}"# } ?? "null"
            return #""\#(n)":{"status":"\#(st)","attempts":1,"started_at":null,"finished_at":null,"error":\#(err),"models":{}}"#
        }.joined(separator: ",")
        return #"{"schema":\#(schema),"revision":3,"asr_model":"\#(asr)","stages":{\#(body)}}"#
    }

    static let allDone = stages(Dictionary(uniqueKeysWithValues: ["transcribe-mic", "transcribe-system", "diarize", "identify", "export"].map { ($0, "succeeded") }))

    static let transcript = """
    {"schema":1,"language":"ru","segments":[
     {"id":"s-2","start_sec":5.0,"end_sec":8.0,"track":"system","speaker_id":"s2","text":"Привет,   как дела?","words":[],"confidence":null},
     {"id":"m-1","start_sec":1.0,"end_sec":4.0,"track":"mic","speaker_id":"owner","text":"Добрый день","words":[],"confidence":0.9},
     {"id":"s-1","start_sec":4.5,"end_sec":6.0,"track":"system","speaker_id":"s1","text":"Давайте начнём","words":[],"confidence":null},
     {"id":"s-3","start_sec":9.0,"end_sec":10.0,"track":"system","speaker_id":null,"text":"Эхо","words":[],"confidence":null}
    ],"speakers":[
     {"id":"owner","track":"mic","name":null,"source":"owner","person_id":null,"confidence":null,"coverage":null,"intervals":[{"start_sec":1.0,"end_sec":4.0}]},
     {"id":"s1","track":"system","name":"Анна","source":"screen","person_id":null,"confidence":0.92,"coverage":0.55,"intervals":[{"start_sec":4.5,"end_sec":6.0}]},
     {"id":"s2","track":"system","name":null,"source":null,"person_id":null,"confidence":null,"coverage":null,"intervals":[{"start_sec":5.0,"end_sec":8.0}]}
    ],"extra":{"future":true}}
    """
}
