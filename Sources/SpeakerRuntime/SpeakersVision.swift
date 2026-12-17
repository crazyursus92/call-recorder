import AppKit
import CoreML
import CoreImage
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers
import Vision

struct SpeakerTile {
    let rect: CGRect
    let score: Double
    var hue: Double? = nil
}

struct SpeakerText {
    let name: String
    let confidence: Double
    let rect: CGRect
    var json: [String: Any] { ["name": name, "confidence": confidence, "rect": speakerRect(rect)] }
}

func speakerRect(_ rect: CGRect) -> [Double] { [rect.minX, rect.minY, rect.width, rect.height] }

// HSV + связные компоненты; прямоугольник принимается только при поддержке всех четырёх сторон.
// Это проверяемая эвристика, не распознавание человека или гарантированное состояние звонка.
func speakerBorderTiles(_ image: CGImage, options: SpeakerOptions,
                        diagnostics: SpeakerAnalysisDiagnostics? = nil) throws -> [SpeakerTile] {
    let width = image.width, height = image.height
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    let rendered = bytes.withUnsafeMutableBytes { raw -> Bool in
        guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height)); return true
    }
    guard rendered else { throw SpeakerProbeError.message("Не создать RGB bitmap") }
    var mask = [UInt8](repeating: 0, count: width * height)
    var hues = [UInt8](repeating: 0, count: mask.count)
    for pixel in mask.indices {
        let index = pixel * 4
        let r = Double(bytes[index]) / 255, g = Double(bytes[index + 1]) / 255, b = Double(bytes[index + 2]) / 255
        let high = max(r, g, b), low = min(r, g, b), delta = high - low
        guard high >= options.brightness, delta > 0, delta / high >= options.saturation else { continue }
        var hue: Double
        if high == r { hue = 60 * ((g - b) / delta).truncatingRemainder(dividingBy: 6) }
        else if high == g { hue = 60 * ((b - r) / delta + 2) }
        else { hue = 60 * ((r - g) / delta + 4) }
        if hue < 0 { hue += 360 }
        let matches = options.hueMin <= options.hueMax ? (options.hueMin...options.hueMax).contains(hue)
            : hue >= options.hueMin || hue <= options.hueMax
        if matches { mask[pixel] = 1; hues[pixel] = UInt8(min(35, Int(hue / 10))) }
    }
    var visited = [UInt8](repeating: 0, count: mask.count), queue: [Int] = []
    var tiles: [SpeakerTile] = []
    for start in mask.indices where mask[start] == 1 && visited[start] == 0 {
        queue.removeAll(keepingCapacity: true); queue.append(start); visited[start] = 1
        var offset = 0, left = width, right = 0, top = height, bottom = 0
        while offset < queue.count {
            let pixel = queue[offset], x = pixel % width, y = pixel / width; offset += 1
            left = min(left, x); right = max(right, x); top = min(top, y); bottom = max(bottom, y)
            // Два пикселя допускают антиалиасинг/небольшой разрыв рамки после downscale.
            for dy in -2...2 where y + dy >= 0 && y + dy < height {
                for dx in -2...2 where x + dx >= 0 && x + dx < width {
                    let neighbor = (y + dy) * width + x + dx
                    if mask[neighbor] == 1 && visited[neighbor] == 0 { visited[neighbor] = 1; queue.append(neighbor) }
                }
            }
        }
        let w = right - left + 1, h = bottom - top + 1
        let geometryOK = w >= max(80, width / 10) && h >= max(60, height / 10) && w <= h * 5 && h <= w * 4
        if !geometryOK && diagnostics == nil { continue }
        let band = max(2, min(6, min(w, h) / 30))
        var topHits = 0, bottomHits = 0, leftHits = 0, rightHits = 0
        for x in left...right {
            if (top...min(bottom, top + band)).contains(where: { mask[$0 * width + x] == 1 }) { topHits += 1 }
            if (max(top, bottom - band)...bottom).contains(where: { mask[$0 * width + x] == 1 }) { bottomHits += 1 }
        }
        for y in top...bottom {
            if (left...min(right, left + band)).contains(where: { mask[y * width + $0] == 1 }) { leftHits += 1 }
            if (max(left, right - band)...right).contains(where: { mask[y * width + $0] == 1 }) { rightHits += 1 }
        }
        let sides = [Double(topHits) / Double(w), Double(bottomHits) / Double(w), Double(leftHits) / Double(h), Double(rightHits) / Double(h)]
        let score = sides.reduce(0, +) / 4
        let rejection: String? = !geometryOK ? "size-or-aspect" : score < options.coverage ? "coverage"
            : sides.min()! < options.coverage * 0.6 ? "missing-side" : queue.count >= w * h / 3 ? "filled-region" : nil
        if rejection != nil && diagnostics == nil { continue }
        var histogram = [Int](repeating: 0, count: 36)
        for pixel in queue { histogram[Int(hues[pixel])] += 1 }
        let dominant = histogram.indices.max(by: { histogram[$0] < histogram[$1] })!
        diagnostics?.borderCandidates.append(["rect": speakerRect(CGRect(x: left, y: top, width: w, height: h)),
            "dominant_hue": Double(dominant * 10 + 5), "coverage": score, "side_coverage": sides,
            "rejected_reason": rejection as Any? ?? NSNull()])
        guard rejection == nil else { continue }
        tiles.append(SpeakerTile(rect: CGRect(x: left, y: top, width: w, height: h), score: score, hue: Double(dominant * 10 + 5)))
    }
    return tiles.sorted { $0.score > $1.score }
}

final class SpeakerOCR {
    let request = VNRecognizeTextRequest()
    let languages: [String]
    private let imageOptions: [VNImageOption: Any]
    init(options: SpeakerOptions) throws {
        imageOptions = options.compute == "cpu" ? [.ciContext: CIContext(options: [.useSoftwareRenderer: true])] : [:]
        request.recognitionLevel = options.ocr == "fast" ? .fast : .accurate
        request.usesLanguageCorrection = false
        request.preferBackgroundProcessing = true
        request.minimumTextHeight = 0
        let supported = try request.supportedRecognitionLanguages()
        languages = ["ru-RU", "en-US"].filter { supported.contains($0) }
        guard languages.contains("ru-RU"), languages.contains("en-US") else {
            throw SpeakerProbeError.message("Vision \(options.ocr) не поддерживает ru-RU + en-US на этой системе. Доступны: \(supported.joined(separator: ", ")). Попробуйте --ocr accurate.")
        }
        request.recognitionLanguages = languages
        if options.compute == "cpu" {
            for (stage, devices) in try request.supportedComputeStageDevices {
                guard let cpu = devices.first(where: { if case .cpu = $0 { return true }; return false }) else {
                    throw SpeakerProbeError.message("Vision не предлагает CPU для этапа \(stage)")
                }
                request.setComputeDevice(cpu, for: stage)
            }
        }
    }
    func recognize(_ image: CGImage, tile: CGRect, band: Double, diagnostics: SpeakerAnalysisDiagnostics? = nil) throws -> [SpeakerText] {
        guard let input = try SpeakerOCRInput.prepare(image, detectorSize: CGSize(width: image.width, height: image.height), tile: tile, band: band) else { return [] }
        return try recognize(input, tile: tile, diagnostics: diagnostics)
    }

    func recognize(_ input: SpeakerOCRInput, tile: CGRect, diagnostics: SpeakerAnalysisDiagnostics? = nil) throws -> [SpeakerText] {
        if diagnostics?.rawOCRCandidates == nil { diagnostics?.rawOCRCandidates = [] }
        diagnostics?.ocrInputs.append(["source_size": [input.sourceSize.width, input.sourceSize.height],
            "source_roi": speakerRect(input.sourceROI), "detector_roi": speakerRect(input.detectorROI),
            "ocr_size": [input.image.width, input.image.height], "upscale": input.upscale,
            "minimum_text_height": Double(request.minimumTextHeight), "language_correction": request.usesLanguageCorrection])
        try VNImageRequestHandler(cgImage: input.image, options: imageOptions).perform([request])
        return (request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            let excluded = ["zoom", "mute", "unmute", "chat", "share", "participants", "leave", "more",
                            "чат", "выйти", "участники", "демонстрация", "настройки", "реакции"]
            let rect = input.rectInDetector(observation.boundingBox)
            let result = SpeakerText(name: text, confidence: Double(candidate.confidence), rect: rect)
            let rejection: String? = text.rangeOfCharacter(from: .letters) == nil || text.count < 2 ? "not-a-name"
                : excluded.contains(text.lowercased()) ? "ui-label" : nil
            if let diagnostics {
                var json = result.json; json["rejected_reason"] = rejection as Any? ?? NSNull()
                diagnostics.rawOCRCandidates?.append(json)
            }
            return rejection == nil ? result : nil
        }.sorted {
            // Подпись обычно слева снизу; все кандидаты остаются в frame JSON для проверки.
            let lhs = ($0.rect.minX - tile.minX) + abs($0.rect.maxY - tile.maxY) * 0.5
            let rhs = ($1.rect.minX - tile.minX) + abs($1.rect.maxY - tile.maxY) * 0.5
            return lhs < rhs
        }
    }
}

struct SpeakerFrame {
    var name: String?
    var confidence = 0.0
    var reason: String
    var how = "border"
    var cacheHit = false
    var tiles: [[String: Any]] = []
    var detectMS = 0.0, ocrMS = 0.0
    var error: String?
}

func speakerAnalyze(_ image: CGImage, options: SpeakerOptions, ocr: SpeakerOCR, singleTileOnly: Bool = false) throws -> SpeakerFrame {
    let start = speakerTime()
    let tiles: [SpeakerTile]
    if options.mode == "speaker-view" {
        let r = options.tile
        tiles = [SpeakerTile(rect: CGRect(x: r.minX * Double(image.width), y: r.minY * Double(image.height),
                                         width: r.width * Double(image.width), height: r.height * Double(image.height)), score: 0.5)]
    } else { tiles = try speakerBorderTiles(image, options: options) }
    var frame = SpeakerFrame(reason: tiles.isEmpty ? "no-border" : "no-name")
    frame.detectMS = (speakerTime() - start) * 1000
    if singleTileOnly && tiles.count != 1 {
        frame.reason = tiles.isEmpty ? "no-border" : "ambiguous-borders"
        frame.tiles = tiles.map { ["rect": speakerRect($0.rect), "dominant_hue": $0.hue as Any? ?? NSNull()] }
        return frame
    }
    var result = speakerReadTiles(image, tiles: tiles, options: options, how: options.mode) {
        try ocr.recognize($0, tile: $1, band: $2)
    }
    result.detectMS = frame.detectMS
    return result
}

// Общий OCR-путь пробников и трекера; closure позволяет проверять кеш без системной модели.
func speakerReadTiles(_ image: CGImage, tiles: [SpeakerTile], options: SpeakerOptions, how: String,
                      recognize: (CGImage, CGRect, Double) throws -> [SpeakerText]) -> SpeakerFrame {
    var frame = SpeakerFrame(reason: tiles.isEmpty ? "no-border" : "no-name", how: how)
    let ocrStart = speakerTime()
    var named: [(SpeakerText, Double)] = []
    var excludedTiles = 0
    for tile in tiles.prefix(8) {
        let texts: [SpeakerText]
        do { texts = try recognize(image, tile.rect, options.nameBand) }
        catch {
            frame.reason = "ocr-error"
            frame.error = "\(String(reflecting: error)); \((error as NSError).userInfo)"
            frame.tiles.append(["rect": speakerRect(tile.rect), "border_score": tile.score,
                                "dominant_hue": tile.hue as Any? ?? NSNull(), "error": frame.error!])
            frame.ocrMS = (speakerTime() - ocrStart) * 1000
            return frame
        }
        let first = texts.first
        let excluded = first.map { text in options.excludedNames.contains { $0.caseInsensitiveCompare(text.name) == .orderedSame } } ?? false
        frame.tiles.append(["rect": speakerRect(tile.rect), "border_score": tile.score,
                            "dominant_hue": tile.hue as Any? ?? NSNull(), "texts": texts.map(\.json), "excluded": excluded])
        if excluded { excludedTiles += 1 }
        else if let first { named.append((first, tile.score)) }
    }
    if tiles.count > 8 { frame.reason = "too-many-borders" }
    else if tiles.count - excludedTiles > 1 { frame.reason = "ambiguous-borders" }
    else if tiles.count == excludedTiles && !tiles.isEmpty { frame.reason = "excluded-local-name" }
    else if named.count == 1 {
        frame.name = named[0].0.name
        frame.confidence = min(how == "speaker-view" ? 0.4 : 1, named[0].0.confidence * named[0].1)
        frame.reason = how == "speaker-view" ? "assumed-speaker-view" : "border-and-label"
    }
    frame.ocrMS = (speakerTime() - ocrStart) * 1000
    return frame
}

func speakerSavePNG(_ image: CGImage, to url: URL) throws {
    guard !FileManager.default.fileExists(atPath: url.path),
          let output = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw SpeakerProbeError.message("Не создать новый PNG: \(url.path)")
    }
    CGImageDestinationAddImage(output, image, nil)
    guard CGImageDestinationFinalize(output) else { throw SpeakerProbeError.message("Ошибка записи PNG: \(url.path)") }
}

func speakerDirectory(_ path: String) throws -> URL {
    let directory = URL(fileURLWithPath: path, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    guard try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty else {
        throw SpeakerProbeError.message("--out DIR должен быть новым или пустым: \(path)")
    }
    return directory
}

@MainActor
func runSpeakerSnapshots(_ options: SpeakerOptions, cancellation: SpeakerCancellation) async throws {
    // У CLI нет NSApplicationMain: инициализируем AppKit/CGS до ScreenCaptureKit.
    let application = NSApplication.shared
    application.setActivationPolicy(.prohibited)
    _ = CGMainDisplayID()
    guard CGPreflightScreenCaptureAccess() else {
        throw SpeakerProbeError.message("Нет права «Запись экрана и системного звука» для Terminal/iTerm/приложения терминала (или callrec, если он указан отдельно). Включите его в Системные настройки → Конфиденциальность и безопасность, перезапустите терминал и повторите. Разрешение только на системный звук недостаточно. Пробник сам не запрашивает доступ и аудио не захватывает.")
    }
    _ = try speakerApplication(options)
    let directory = try speakerDirectory(options.out!)
    let ocr = try SpeakerOCR(options: options)
    let output = try SpeakerOutput(path: directory.appendingPathComponent("frames.jsonl").path)
    let timelineURL = directory.appendingPathComponent("timeline.json")
    try Data("[\n".utf8).write(to: timelineURL, options: .withoutOverwriting)
    let timeline = try FileHandle(forWritingTo: timelineURL)
    try timeline.seekToEnd()
    let start = speakerTime(), cpuStart = speakerCPU(), deadline = start + options.seconds!
    var index = 0, previousName: String?, emitted = false, windowID: CGWindowID?
    defer {
        // Конец диапазона наблюдения явный, в том числе при ошибке API/закрытии окна.
        if emitted { try? timeline.write(contentsOf: Data(",\n".utf8)) }
        if let end = try? speakerJSON(["t": speakerTime() - start, "name": NSNull(), "confidence": 0,
                                      "how": options.mode, "reason": "probe-ended"] as [String: Any]) {
            try? timeline.write(contentsOf: end)
        }
        try? timeline.write(contentsOf: Data("\n]\n".utf8)); try? timeline.close()
    }
    try output.emit(["type": "session", "startedAt": speakerDate(), "monotonicStart": start,
                     "app": options.bundleID, "mode": options.mode,
                     "interval": options.interval, "width": options.width, "languages": ocr.languages, "compute": options.compute,
                     "hue": [options.hueMin, options.hueMax], "saturation": options.saturation, "brightness": options.brightness,
                     "coverage": options.coverage, "nameBand": options.nameBand, "tile": speakerRect(options.tile),
                     "excludedNames": options.excludedNames, "confidence_calibrated": false])
    if options.app == "telemost" { speakerLog("Цвет рамки Телемоста неизвестен: широкий поиск. Проверьте PNG и dominant_hue, затем сузьте --hue-min/--hue-max.") }
    while !cancellation.stopped, speakerTime() < deadline {
        let tick = speakerTime(), cpuTick = speakerCPU()
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let windows = content.windows.filter {
            $0.owningApplication?.bundleIdentifier == options.bundleID && $0.windowLayer == 0 && $0.frame.width >= 100 && $0.frame.height >= 100
        }
        guard let window = options.windowID.flatMap({ id in windows.first { $0.windowID == id } })
            ?? (options.windowID == nil ? windows.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) : nil) else {
            throw SpeakerProbeError.message("Нет доступного окна \(options.app)\(options.windowID.map { " ID=\($0)" } ?? ""). Откройте/разверните окно звонка, проверьте право экрана. Рабочий стол не захватывается.")
        }
        if windowID != window.windowID {
            windowID = window.windowID
            try output.emit(["type": "window", "id": window.windowID, "title": window.title ?? "", "frame": speakerRect(window.frame),
                             "candidates": windows.map { ["id": $0.windowID, "title": $0.title ?? "", "frame": speakerRect($0.frame)] as [String: Any] }])
        }
        let config = SCStreamConfiguration()
        let scale = min(1, Double(options.width) / window.frame.width)
        config.width = max(1, Int(window.frame.width * scale)); config.height = max(1, Int(window.frame.height * scale))
        config.showsCursor = false; config.capturesAudio = false; config.scalesToFit = true
        config.ignoreShadowsSingleWindow = true
        let captureStart = speakerTime()
        let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: config)
        let captureEnd = speakerTime(), captureMS = (captureEnd - tick) * 1000
        try autoreleasepool {
            let frame = try speakerAnalyze(image, options: options, ocr: ocr)
            let pngName = String(format: "frame-%06d.png", index)
            let pngStart = speakerTime()
            try speakerSavePNG(image, to: directory.appendingPathComponent(pngName))
            let pngMS = (speakerTime() - pngStart) * 1000
            let t = (captureStart + captureEnd) / 2 - start, frameCPU = speakerCPU() - cpuTick
            let record: [String: Any] = ["type": "frame", "t": t, "capture_uncertainty_ms": (captureEnd - captureStart) * 500,
                "name": frame.name as Any? ?? NSNull(), "confidence": frame.confidence, "how": options.mode,
                "reason": frame.reason, "tiles": frame.tiles, "png": pngName, "window_id": window.windowID,
                "error": frame.error as Any? ?? NSNull(),
                "capture_ms": captureMS, "detector_ms": frame.detectMS, "ocr_ms": frame.ocrMS, "png_ms": pngMS,
                "cpu_sec": frameCPU, "cpu_percent_at_interval": frameCPU / options.interval * 100]
            try output.emit(record)
            try speakerJSON(record).write(to: directory.appendingPathComponent(String(format: "frame-%06d.json", index)), options: .withoutOverwriting)
            if !emitted || previousName != frame.name {
                if emitted { try timeline.write(contentsOf: Data(",\n".utf8)) }
                // Событие null явно прерывает известное имя, не растягивает прошлую реплику через пропуск.
                try timeline.write(contentsOf: speakerJSON(["t": t, "name": frame.name as Any? ?? NSNull(),
                    "confidence": frame.confidence, "how": options.mode, "reason": frame.reason]))
                previousName = frame.name; emitted = true
            }
        }
        index += 1
        speakerSampleMetrics()
        let next = min(deadline, tick + options.interval)
        while !cancellation.stopped, speakerTime() < next {
            try await Task.sleep(nanoseconds: UInt64(min(0.05, max(0, next - speakerTime())) * 1_000_000_000))
        }
    }
    let wall = max(0.000001, speakerTime() - start), cpu = speakerCPU() - cpuStart
    try output.emit(["type": "summary", "frames": index, "wall_sec": wall, "cpu_sec": cpu, "cpu_percent": cpu / wall * 100])
}
