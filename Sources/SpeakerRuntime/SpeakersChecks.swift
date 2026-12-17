import AppKit
import CoreText

// Изолированный smoke/benchmark без приложений, TCC, HAL, микрофона и захвата экрана.
func runSpeakerChecks(_ options: SpeakerOptions) throws {
    let directory = try speakerDirectory(options.out!)
    var checks = 0
    func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw SpeakerProbeError.message("Проверка не прошла: \(message)") }
        checks += 1
    }
    let invalid = [
        ["speakers-snap", "--app", "zoom", "--seconds", "nan", "--out", "x"],
        ["speakers-ax", "--app", "zoom", "--watch", "-1"],
        ["speakers-ax", "--app", "zoom", "--app", "telemost"],
        ["speakers-ax", "--app", "other"],
        ["speakers-snap", "--app", "zoom", "--seconds", "1", "--out", "x", "--tile", "0,0,1,1"],
        ["speakers-snap", "--app", "zoom", "--seconds", "1", "--out", "x", "--interval", "inf"],
        ["speakers-snap", "--app", "zoom", "--seconds", "1", "--out", "x", "--width", "0"],
        ["speakers-ax", "--app", "zoom", "--seconds", "1"],
    ]
    for args in invalid {
        var rejected = false
        do { _ = try SpeakerOptions(args) } catch { rejected = true }
        try check(rejected, "парсер отклоняет \(args)")
    }
    let telemost = try SpeakerOptions(["speakers-ax", "--app", "telemost", "--watch", "4"])
    try check(telemost.bundleID == "ru.yandex.desktop.telemost" && telemost.seconds == 4, "AX flags")
    var visual = try SpeakerOptions(["speakers-snap", "--app", "zoom", "--seconds", "1", "--out", "unused"])
    visual.compute = options.compute
    let base = SpeakerAXSnapshot(attributes: ["/x": ["AXTitle": "Анна", "AXSelected": "0"]])
    try check(speakerAXDiff(previous: base.attributes, current: base, t: 1).isEmpty, "AX unchanged")
    let changed = SpeakerAXSnapshot(attributes: ["/x": ["AXTitle": "Анна", "AXSelected": "1"]])
    try check(speakerAXDiff(previous: base.attributes, current: changed, t: 1).count == 1, "AX changed")
    try check(speakerAXDiff(previous: base.attributes, current: SpeakerAXSnapshot(complete: false), t: 1).isEmpty, "AX partial не удаляет")
    try check(speakerAXDiff(previous: base.attributes, current: SpeakerAXSnapshot(), t: 1).count == 2, "AX removed")

    let image = try speakerFixture(active: 1)
    try speakerSavePNG(image, to: directory.appendingPathComponent("synthetic.png"))
    let tiles = try speakerBorderTiles(image, options: visual)
    try check(tiles.count == 1, "одна рамка")
    try check(abs(tiles[0].rect.minX - 22) <= 2 && abs(tiles[0].rect.minY - 58) <= 2, "координаты от верхнего левого угла")
    let empty = try speakerFixture(active: 0)
    let emptyTiles = try speakerBorderTiles(empty, options: visual)
    try check(emptyTiles.isEmpty, "пустой кадр без рамки")
    let two = try speakerFixture(active: 2)
    let twoTiles = try speakerBorderTiles(two, options: visual)
    try check(twoTiles.count == 2, "две рамки")
    visual.hueMin = 200; visual.hueMax = 280
    let blueTiles = try speakerBorderTiles(image, options: visual)
    try check(blueTiles.isEmpty, "настройка цвета")
    visual.hueMin = 45; visual.hueMax = 170
    let detectorStart = speakerTime(), detectorCPU = speakerCPU()
    for _ in 0..<120 {
        let count = try autoreleasepool { try speakerBorderTiles(image, options: visual).count }
        try check(count == 1, "повторный поиск рамки")
    }
    let detectorWall = speakerTime() - detectorStart, detectorUsedCPU = speakerCPU() - detectorCPU
    let coreSummary: [String: Any] = ["checks": checks, "synthetic_only": true, "frames": 120,
        "detector_wall_sec": detectorWall, "detector_cpu_sec": detectorUsedCPU,
        "detector_ms_per_frame": detectorWall / 120 * 1000,
        "detector_cpu_percent_at_2s": detectorUsedCPU / 120 / 2 * 100,
        "ocr_measured": false, "capture_measured": false, "png_measured": false]
    try speakerJSON(coreSummary).write(to: directory.appendingPathComponent("core-checks.json"), options: .withoutOverwriting)
    print(String(data: try speakerJSON(coreSummary), encoding: .utf8)!)
    speakerLog("speakers-check: \(checks) проверок парсера/AX diff/рамок прошли; загрузка Vision")
    let ocr: SpeakerOCR
    do { ocr = try SpeakerOCR(options: visual) }
    catch { throw SpeakerProbeError.message("Инициализация Vision: \(String(reflecting: error)); \((error as NSError).userInfo)") }
    let start = speakerTime(), cpu = speakerCPU()
    var timings: [[String: Double]] = []
    for index in 0..<12 {
        let frame: SpeakerFrame
        do { frame = try autoreleasepool { try speakerAnalyze(image, options: visual, ocr: ocr) } }
        catch { throw SpeakerProbeError.message("OCR кадра \(index): \(String(reflecting: error)); \((error as NSError).userInfo)") }
        try check(frame.name == "Анна Иванова", "русское имя OCR, кадр \(index): \(frame.name ?? "nil"), error=\(frame.error ?? "none")")
        timings.append(["detector_ms": frame.detectMS, "ocr_ms": frame.ocrMS])
    }
    let benchmarkWall = speakerTime() - start, benchmarkCPU = speakerCPU() - cpu
    let ambiguous = try speakerAnalyze(two, options: visual, ocr: ocr)
    try check(ambiguous.name == nil && ambiguous.reason == "ambiguous-borders", "две рамки — неизвестный")
    visual.excludedNames = ["Анна Иванова"]
    let excluded = try speakerAnalyze(image, options: visual, ocr: ocr)
    try check(excluded.name == nil && excluded.reason == "excluded-local-name", "свой участник исключён")
    let remote = try speakerAnalyze(two, options: visual, ocr: ocr)
    try check(remote.name == "Alex Smith", "оставшийся удалённый участник")
    visual.excludedNames = []; visual.mode = "speaker-view"
    visual.tile = CGRect(x: 24.0 / 960, y: 60.0 / 540, width: 430.0 / 960, height: 330.0 / 540)
    let speaker = try speakerAnalyze(empty, options: visual, ocr: ocr)
    try check(speaker.name == "Анна Иванова" && speaker.confidence <= 0.5, "режим докладчика с ROI")
    let summary: [String: Any] = ["checks": checks, "synthetic_only": true, "frames": timings.count,
        "image_width": image.width, "image_height": image.height, "languages": ocr.languages, "compute": options.compute,
        "wall_sec": benchmarkWall, "cpu_sec": benchmarkCPU,
        "estimated_cpu_percent_at_2s": benchmarkCPU / Double(timings.count) / 2 * 100,
        "timings": timings, "capture_measured": false, "png_measured": false]
    try speakerJSON(summary).write(to: directory.appendingPathComponent("checks.json"), options: .withoutOverwriting)
    print(String(data: try speakerJSON(summary), encoding: .utf8)!)
    speakerSampleMetrics()
}

func speakerFixture(active: Int) throws -> CGImage {
    let width = 960, height = 540
    guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        throw SpeakerProbeError.message("Не создать synthetic fixture")
    }
    context.setFillColor(CGColor(gray: 0.06, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    for index in 0..<2 {
        let tile = CGRect(x: 24 + index * 480, y: 150, width: 430, height: 330)
        context.setFillColor(CGColor(gray: 0.12, alpha: 1)); context.fill(tile)
        if index < active {
            context.setStrokeColor(CGColor(red: 0.3, green: 0.95, blue: 0.1, alpha: 1))
            context.setLineWidth(4); context.stroke(tile)
        }
        let text = NSAttributedString(string: index == 0 ? "Анна Иванова" : "Alex Smith", attributes: [
            .font: CTFontCreateWithName("Helvetica" as CFString, 25, nil),
            .foregroundColor: CGColor(gray: 1, alpha: 1),
        ])
        context.textPosition = CGPoint(x: tile.minX + 16, y: tile.minY + 18)
        CTLineDraw(CTLineCreateWithAttributedString(text), context)
    }
    guard let image = context.makeImage() else { throw SpeakerProbeError.message("Не создать CGImage fixture") }
    return image
}
