import AppKit
import Darwin
import Foundation

enum SpeakerProbeError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case let .message(text) = self { return text }; return nil }
}

struct SpeakerOptions {
    static let help = """
    Разведка говорящего; аудио не записывается, сеть не используется.
    callrec speakers-ax --app zoom|telemost [--watch SECONDS] [--out FILE]
      [--ax-timeout 0.2] [--scan-budget 3]
    callrec speakers-snap --app zoom|telemost --seconds N [--interval 2] --out DIR
      [--window-id ID] [--width 1024] [--mode border|speaker-view]
      [--hue-min DEG --hue-max DEG] [--saturation 0.5] [--brightness 0.5]
      [--coverage 0.55] [--name-band 0.30] [--ocr accurate|fast] [--compute auto|cpu]
      [--tile x,y,width,height] [--exclude-name NAME] (можно повторять)
    callrec speakers-check --out DIR [--compute auto|cpu]
      Синтетическая проверка детектора/OCR и парсинга, без прав и снимков экрана.
    --tile: доли 0…1, начало в левом верхнем углу PNG; только для speaker-view.
    Zoom: hue 45…170°; Телемост: все оттенки 0…360°, уточните по dominant_hue и PNG.
    confidence — оценка эвристики, а не вероятность правильной личности.
    Режим speaker-view предполагает, что пользователь сам включил вид докладчика.
    AX FILE и файлы в DIR создаются заново, существующие не перезаписываются.
    """
    let command: String
    var app = "zoom"
    var bundleID: String { app == "zoom" ? "us.zoom.xos" : "ru.yandex.desktop.telemost" }
    var seconds: Double?
    var interval = 2.0
    var out: String?
    var axTimeout: Float = 0.2
    var scanBudget = 3.0
    var windowID: UInt32?
    var width = 1024
    var mode = "border"
    var hueMin = 45.0, hueMax = 170.0, saturation = 0.5, brightness = 0.5
    var coverage = 0.55, nameBand = 0.30
    var ocr = "accurate"
    var compute = "auto"
    var tile = CGRect(x: 0, y: 0, width: 1, height: 1)
    var excludedNames: [String] = []

    init(_ args: [String]) throws {
        guard let command = args.first, ["speakers-ax", "speakers-snap", "speakers-check"].contains(command) else {
            throw SpeakerProbeError.message(Self.help)
        }
        self.command = command
        let ax = Set(["--app", "--watch", "--out", "--ax-timeout", "--scan-budget"])
        let snap = Set(["--app", "--seconds", "--interval", "--out", "--window-id", "--width", "--mode",
                        "--hue-min", "--hue-max", "--saturation", "--brightness", "--coverage", "--name-band",
                        "--ocr", "--compute", "--tile", "--exclude-name"])
        let allowed = command == "speakers-ax" ? ax : command == "speakers-snap" ? snap : ["--out", "--compute"]
        var seen = Set<String>(), index = 1
        while index < args.count {
            let key = args[index]
            guard allowed.contains(key), index + 1 < args.count else {
                throw SpeakerProbeError.message("Неизвестный параметр или нет значения: \(key)\n\(Self.help)")
            }
            guard seen.insert(key).inserted || key == "--exclude-name" else {
                throw SpeakerProbeError.message("Повторный параметр: \(key)")
            }
            let value = args[index + 1]
            func number(_ low: Double, _ high: Double) throws -> Double {
                guard let n = Double(value), n.isFinite, (low...high).contains(n) else {
                    throw SpeakerProbeError.message("\(key): требуется число \(low)…\(high)")
                }
                return n
            }
            switch key {
            case "--app":
                guard ["zoom", "telemost"].contains(value) else { throw SpeakerProbeError.message("--app: zoom или telemost") }
                app = value
            case "--watch", "--seconds": seconds = try number(0.01, 86400)
            case "--interval": interval = try number(0.1, 3600)
            case "--out":
                guard !value.isEmpty else { throw SpeakerProbeError.message("Пустой --out") }
                out = value
            case "--ax-timeout": axTimeout = Float(try number(0.01, 5))
            case "--scan-budget": scanBudget = try number(0.1, 120)
            case "--window-id":
                guard let id = UInt32(value), id > 0 else { throw SpeakerProbeError.message("Неверный ID окна") }
                windowID = id
            case "--width":
                guard let n = Int(value), (320...2560).contains(n) else { throw SpeakerProbeError.message("--width: 320…2560") }
                width = n
            case "--mode":
                guard ["border", "speaker-view"].contains(value) else { throw SpeakerProbeError.message("--mode: border или speaker-view") }
                mode = value
            case "--hue-min": hueMin = try number(0, 360)
            case "--hue-max": hueMax = try number(0, 360)
            case "--saturation": saturation = try number(0, 1)
            case "--brightness": brightness = try number(0, 1)
            case "--coverage": coverage = try number(0.1, 1)
            case "--name-band": nameBand = try number(0.05, 0.75)
            case "--ocr":
                guard ["accurate", "fast"].contains(value) else { throw SpeakerProbeError.message("--ocr: accurate или fast") }
                ocr = value
            case "--compute":
                guard ["auto", "cpu"].contains(value) else { throw SpeakerProbeError.message("--compute: auto или cpu") }
                compute = value
            case "--tile":
                let parts = value.split(separator: ",", omittingEmptySubsequences: false).compactMap { Double($0) }
                guard parts.count == 4, parts.allSatisfy({ $0.isFinite && (0...1).contains($0) }),
                      parts[2] > 0, parts[3] > 0, parts[0] + parts[2] <= 1, parts[1] + parts[3] <= 1 else {
                    throw SpeakerProbeError.message("--tile: x,y,width,height в долях 0…1 внутри изображения")
                }
                tile = CGRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
            case "--exclude-name":
                guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw SpeakerProbeError.message("Пустое имя") }
                excludedNames.append(value)
            default: break
            }
            index += 2
        }
        if command != "speakers-check", !seen.contains("--app") { throw SpeakerProbeError.message("Нужен --app zoom|telemost") }
        if command != "speakers-ax", out == nil { throw SpeakerProbeError.message("Нужен --out DIR") }
        if command == "speakers-snap", seconds == nil { throw SpeakerProbeError.message("Нужен --seconds N") }
        if seen.contains("--tile"), mode != "speaker-view" { throw SpeakerProbeError.message("--tile требует --mode speaker-view") }
        if app == "telemost" {
            if !seen.contains("--hue-min") { hueMin = 0 }
            if !seen.contains("--hue-max") { hueMax = 360 }
        }
    }
}

func speakerLog(_ text: String) { FileHandle.standardError.write(Data((text + "\n").utf8)) }
func speakerTime() -> Double { ProcessInfo.processInfo.systemUptime }
func speakerDate() -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: Date())
}
func speakerCPU() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
        + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
}
func speakerJSON(_ object: Any) throws -> Data {
    try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .fragmentsAllowed])
}

final class SpeakerOutput {
    private let file: FileHandle?
    init(path: String?) throws {
        if let path {
            let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
            guard descriptor >= 0 else { throw SpeakerProbeError.message("Не создать новый файл \(path): \(String(cString: strerror(errno)))") }
            file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        } else { file = nil }
    }
    func emit(_ object: [String: Any]) throws {
        var data = try speakerJSON(object); data.append(10)
        try file?.write(contentsOf: data)
        try FileHandle.standardOutput.write(contentsOf: data)
    }
}

// Остановка не оставляет незакрытый JSON-массив; длительные API завершают текущий вызов.
final class SpeakerCancellation {
    private(set) var stopped = false
    private var sources: [DispatchSourceSignal] = []
    init() {
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in self?.stopped = true }
            source.resume(); sources.append(source)
        }
    }
    deinit { for source in sources { source.cancel() } }
    func wait(until: Double) {
        while !stopped, speakerTime() < until {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: min(0.05, max(0, until - speakerTime()))))
        }
    }
}

func speakerApplication(_ options: SpeakerOptions) throws -> NSRunningApplication {
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: options.bundleID)
    guard let app = apps.first(where: { !$0.isTerminated }) else {
        throw SpeakerProbeError.message("\(options.app) (\(options.bundleID)) не найден среди доступных этому процессу приложений. Если он уже открыт, запустите CLI из пользовательского Terminal вне agent sandbox. Пробник приложение и звонок сам не открывает.")
    }
    return app
}

public func runSpeakersCommand(_ args: [String]) throws {
    if args.count == 2, args[1] == "--help" { print(SpeakerOptions.help); return }
    let options = try SpeakerOptions(args)
    if options.command == "speakers-ax" { try runSpeakerAX(options); return }
    if options.command == "speakers-check" { try runSpeakerChecks(options); return }
    let cancellation = SpeakerCancellation()
    var result: Result<Void, Error>?
    Task { @MainActor in
        do { try await runSpeakerSnapshots(options, cancellation: cancellation); result = .success(()) }
        catch { result = .failure(error) }
    }
    while result == nil { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }
    try result!.get()
}
