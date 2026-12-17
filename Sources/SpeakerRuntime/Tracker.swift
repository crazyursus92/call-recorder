import AppKit
import SpeakerDebugStorage
import ScreenCaptureKit
import SpeakerCore
import os

private let trackerLog = Logger(subsystem: "org.aozhiganov.callrecorder", category: "speakers")

@_cdecl("callrecRunSpeakerTracker")
public func callrecRunSpeakerTracker(_ encodedArguments: UnsafePointer<CChar>) -> Int32 {
    do {
        let args = try JSONDecoder().decode([String].self, from: Data(String(cString: encodedArguments).utf8))
        guard args.count >= 6, args[0] == "--speaker-tracker", args[2] == "--app",
              ["zoom", "telemost"].contains(args[3]), args[4] == "--pid",
              let pid = Int32(args[5]), pid > 0 else { throw SpeakerFiles.error("Неверные аргументы speaker-tracker") }
        var synthetic: Double?
        if args.count != 6 {
            guard args.count == 8, args[6] == "--synthetic", let seconds = Double(args[7]),
                  seconds.isFinite, seconds > 0, seconds <= 3600 else { throw SpeakerFiles.error("Неверный synthetic duration") }
            synthetic = seconds
        }
        let parent = getppid()
        guard parent > 1 else { return 0 }
        // Истечение родителя прерывает и зависший системный API. JSONL уже на диске.
        let parentWatch = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .global())
        parentWatch.setEventHandler { exit(0) }; parentWatch.resume()
        defer { parentWatch.cancel() }
        let cancellation = SpeakerCancellation()
        var result: Result<Void, Error>?
        Task { @MainActor in
            do {
                try await trackSpeakers(directory: URL(fileURLWithPath: args[1]), app: args[3], pid: pid,
                                        parent: parent, synthetic: synthetic, cancellation: cancellation)
                result = .success(())
            } catch { result = .failure(error) }
        }
        while result == nil { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }
        try result!.get(); return 0
    } catch {
        trackerLog.error("tracker exited: \(error.localizedDescription, privacy: .private)")
        if ProcessInfo.processInfo.environment["CALLRECORDER_METRICS"] == "1" { speakerLog("tracker failed: \(error.localizedDescription)") }
        return 1
    }
}

@MainActor
private func trackSpeakers(directory: URL, app: String, pid: pid_t, parent: pid_t, synthetic: Double?,
                           cancellation: SpeakerCancellation) async throws {
    NSApplication.shared.setActivationPolicy(.prohibited)
    _ = CGMainDisplayID()
    guard synthetic != nil || CGPreflightScreenCaptureAccess() else { return }
    let startedAt = try SpeakerFiles.captureStart(in: directory), clock = SpeakerClock(startedAt: startedAt)
    let options = try SpeakerOptions(["speakers-snap", "--app", app, "--seconds", "1", "--out", directory.path])
    var journal = try SpeakerJournal(directory: directory, app: options.bundleID)
    defer { try? journal.close() }
    let ocr = try SpeakerOCR(options: options)
    let analyzer = SpeakerTrackerAnalyzer()
    let fixture = try synthetic.map { _ in try speakerFixture(active: 1) }
    let configuration: SpeakerTrackerConfiguration
    if let raw = ProcessInfo.processInfo.environment[SpeakerTrackerConfiguration.environmentKey] {
        configuration = try JSONDecoder().decode(SpeakerTrackerConfiguration.self, from: Data(raw.utf8))
    } else { configuration = SpeakerTrackerConfiguration() }
    var debugStore: SpeakerDebugStore?
    if let root = configuration.debugRoot {
        do { debugStore = try SpeakerDebugStore(root: root, recordingID: directory.lastPathComponent) }
        catch { trackerLog.error("speaker-debug unavailable: \(error.localizedDescription, privacy: .private)") }
    }
    var ownNames = SpeakerOwnNameFilter(names: configuration.ownNames)
    let start = speakerTime(), cpuStart = speakerCPU()
    var frames = 0, failures = 0, lastWindow: UInt32?, candidates: [SpeakerWindow] = []
    var peakFootprint: UInt64 = 0
    var ocrCalls = 0, cacheHits = 0
    var nextOCR = 0.0, consecutiveErrors = 0
    trackerLog.info("started pid=\(pid, privacy: .public) app=\(app, privacy: .public)")
    while !cancellation.stopped, getppid() == parent, synthetic.map({ speakerTime() - start < $0 }) ?? true {
        let tick = speakerTime()
        var sample = SpeakerSample(t: clock.time(), name: nil, conf: 0, reason: "window-unavailable")
        let diagnostics = debugStore == nil ? nil : SpeakerAnalysisDiagnostics()
        var debugImage: CGImage?, debugWindow: [String: Any]?, debugFrame: SpeakerFrame?
        var nativeImage: CGImage?
        do {
            let image: CGImage?
            var windowTitle = ""
            if let fixture {
                image = fixture
                debugWindow = ["id": 0, "title": "synthetic", "frame": [0, 0, fixture.width, fixture.height]]
            }
            else {
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                let windows = content.windows.filter { $0.owningApplication?.processID == pid && $0.isOnScreen && $0.windowLayer == 0 }
                let list = windows.map { SpeakerWindow(id: $0.windowID, title: $0.title ?? "", area: $0.frame.width * $0.frame.height) }
                if list != candidates {
                    candidates = list
                    for window in list { trackerLog.info("candidate id=\(window.id, privacy: .public) area=\(window.area, privacy: .public) title=\(window.title, privacy: .private)") }
                }
                if let chosen = SpeakerWindow.choose(list, app: app), let window = windows.first(where: { $0.windowID == chosen.id }) {
                    if lastWindow != chosen.id { trackerLog.info("selected window=\(chosen.id, privacy: .public)"); lastWindow = chosen.id; analyzer.reset() }
                    windowTitle = chosen.title
                    if diagnostics != nil { debugWindow = ["id": chosen.id, "title": chosen.title, "frame": speakerRect(window.frame)] }
                    let filter = SCContentFilter(desktopIndependentWindow: window), config = SCStreamConfiguration()
                    let nativeSize = speakerNativeCaptureSize(contentSize: filter.contentRect.size, pointPixelScale: Double(filter.pointPixelScale))
                    config.width = Int(nativeSize.width); config.height = Int(nativeSize.height)
                    config.captureResolution = .best
                    config.showsCursor = false; config.capturesAudio = false; config.ignoreShadowsSingleWindow = true
                    nativeImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                    image = try autoreleasepool { try speakerDetectorImage(nativeImage!) }
                } else { image = nil }
            }
            if diagnostics != nil { debugImage = image }
            if let image, speakerTime() >= nextOCR {
                let capturedAt = clock.time()
                sample = try autoreleasepool {
                    let frame = try analyzer.analyze(image, options: options, now: speakerTime(), windowTitle: windowTitle, diagnostics: diagnostics) { detectorImage, tile, band in
                        ocrCalls += 1
                        let input = try autoreleasepool {
                            try SpeakerOCRInput.prepare(nativeImage ?? detectorImage, detectorSize: CGSize(width: detectorImage.width, height: detectorImage.height), tile: tile, band: band)
                        }
                        // Кроп скопирован: полный Retina-кадр не живёт одновременно с OCR.
                        nativeImage = nil
                        guard let input else { return [] }
                        return try ocr.recognize(input, tile: tile, diagnostics: diagnostics)
                    }
                    if diagnostics != nil { debugFrame = frame }
                    if frame.cacheHit { cacheHits += 1 }
                    if frame.error != nil {
                        failures += 1; consecutiveErrors += 1
                        nextOCR = speakerTime() + min(60, pow(2, Double(min(6, consecutiveErrors))) * 5)
                        trackerLog.error("OCR недоступен; пауза перед повтором, error=\(frame.error!, privacy: .private)")
                    } else { consecutiveErrors = 0 }
                    if app == "telemost" {
                        for tile in frame.tiles { if let hue = tile["dominant_hue"] as? Double { trackerLog.info("border dominant_hue=\(hue, privacy: .public)") } }
                    }
                    return ownNames.apply(to: SpeakerSample(t: capturedAt, name: frame.name,
                        conf: frame.name == nil ? 0 : frame.confidence, how: frame.how, reason: frame.reason))
                }
            } else if let image {
                sample.reason = "ocr-backoff"
                if let diagnostics {
                    // Даже при недоступном OCR сохраняем геометрию проблемного кадра.
                    _ = try speakerBorderTiles(image, options: options, diagnostics: diagnostics)
                    if let tile = try speakerDominantTile(image) { diagnostics.dominantTile = ["rect": speakerRect(tile.rect), "score": tile.score] }
                    diagnostics.dominantReason = diagnostics.dominantTile == nil ? "no-unique-dominant-tile" : "candidate"
                }
            }
            else { analyzer.reset() }
        } catch { analyzer.reset(); failures += 1; sample.reason = "capture-unavailable"; trackerLog.debug("capture skipped: \(error.localizedDescription, privacy: .private)") }
        nativeImage = nil // cache hit/no-border/backoff тоже не удерживают большой кадр до следующего тика
        guard !cancellation.stopped, getppid() == parent else { break }
        try journal.append(sample)
        if let diagnostics, let store = debugStore {
            do {
                try autoreleasepool {
                    var metadata = diagnostics.metadata(window: debugWindow, frame: debugFrame)
                    metadata["detector"] = ["hue": [options.hueMin, options.hueMax], "saturation": options.saturation,
                        "brightness": options.brightness, "coverage": options.coverage, "name_band": options.nameBand] as [String: Any]
                    metadata["image_size"] = debugImage.map { [$0.width, $0.height] } as Any? ?? NSNull()
                    try store.append(sample, metadata: metadata) {
                        try debugImage.map(speakerDebugJPEG)
                    }
                }
            } catch {
                trackerLog.error("speaker-debug write failed; disabled for call: \(error.localizedDescription, privacy: .private)")
                debugStore = nil
            }
        }
        frames += 1
        if frames % 5 == 0 {
            peakFootprint = max(peakFootprint, trackerFootprint(peak: true))
            if synthetic != nil {
                print("tracker seconds=\(Int(speakerTime() - start)) frames=\(frames) errors=\(failures) ocr_calls=\(ocrCalls) cache_hits=\(cacheHits) cpu_sec=\(speakerCPU() - cpuStart) footprint=\(trackerFootprint())")
                fflush(stdout)
            }
        }
        let next = min(tick + 2, start + (synthetic ?? .infinity))
        while !cancellation.stopped, speakerTime() < next {
            try await Task.sleep(nanoseconds: UInt64(min(0.1, max(0, next - speakerTime())) * 1_000_000_000))
        }
    }
    try journal.append(SpeakerSample(t: clock.time(), name: nil, conf: 0, reason: "tracker-stopped"))
    if synthetic != nil {
        let wall = max(0.001, speakerTime() - start)
        print("tracker summary wall=\(wall) frames=\(frames) ocr_or_capture_errors=\(failures) ocr_calls=\(ocrCalls) cache_hits=\(cacheHits) cpu_percent=\((speakerCPU() - cpuStart) / wall * 100) peak_footprint=\(max(peakFootprint, trackerFootprint(peak: true)))")
    }
    trackerLog.info("stopped samples=\(frames, privacy: .public) errors=\(failures, privacy: .public)")
}

private func trackerFootprint(peak: Bool = false) -> UInt64 {
    var info = task_vm_info_data_t(), count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let status = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return status == KERN_SUCCESS ? (peak ? UInt64(max(0, info.ledger_phys_footprint_peak)) : info.phys_footprint) : 0
}

// Пробники используют тот же измеритель, не подтягивая аудиограф в dylib.
func speakerSampleMetrics() {
    guard ProcessInfo.processInfo.environment["CALLRECORDER_METRICS"] == "1" else { return }
    print("speaker metrics cpu_sec=\(speakerCPU()) phys_footprint=\(trackerFootprint())")
    fflush(stdout)
}
