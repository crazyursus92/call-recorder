import CoreGraphics
import SpeakerDebugStorage
import Foundation
import SpeakerCore
import XCTest
import ImageIO
@testable import SpeakerRuntime

final class SpeakerTrackerAnalyzerTests: XCTestCase {
    func testDebugJPEGIsSmallAndDecodable() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 2048, height: 1200, bitsPerComponent: 8, bytesPerRow: 2048 * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(gray: 0.4, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 2048, height: 1200))
        let jpeg = try speakerDebugJPEG(XCTUnwrap(context.makeImage()))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 1024); XCTAssertEqual(image.height, 600)
        XCTAssertEqual(CGImageSourceGetType(source) as String?, "public.jpeg")
    }

    func testDebugContainsRejectedBordersAndCachedOCRCandidates() throws {
        let analyzer = SpeakerTrackerAnalyzer(), diagnostics = SpeakerAnalysisDiagnostics()
        let image = try fixture([small, CGRect(x: 600, y: 100, width: 25, height: 25)], border: true)
        let frame = try analyzer.analyze(image, options: options(), now: 0, diagnostics: diagnostics) { _, rect, _ in self.text(rect) }
        XCTAssertEqual(diagnostics.borderCandidates.count, 2)
        XCTAssertEqual(diagnostics.borderCandidates.filter { $0["rejected_reason"] is NSNull }.count, 1)
        XCTAssertEqual(diagnostics.borderCandidates.filter { $0["rejected_reason"] as? String == "size-or-aspect" }.count, 1)
        for candidate in diagnostics.borderCandidates {
            XCTAssertNotNil(candidate["rect"]); XCTAssertNotNil(candidate["dominant_hue"]); XCTAssertNotNil(candidate["coverage"])
        }
        let cached = try analyzer.analyze(image, options: options(), now: 2, diagnostics: SpeakerAnalysisDiagnostics()) { _, _, _ in
            XCTFail("cache hit must not invoke OCR"); return []
        }
        let metadata = diagnostics.metadata(window: ["id": 5, "title": "Meeting", "frame": [1, 2, 960, 540]], frame: cached)
        XCTAssertEqual((metadata["ocr_candidates"] as? [[String: Any]])?.first?["name"] as? String, frame.name)
        XCTAssertEqual(metadata["ocr_cached"] as? Bool, true)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(metadata))
    }

    func testDebugDominantTileExplainsUnborderedWindow() throws {
        let diagnostics = SpeakerAnalysisDiagnostics()
        let frame = try SpeakerTrackerAnalyzer().analyze(fixture([dominant]), options: options(), now: 0, diagnostics: diagnostics) {
            _, rect, _ in self.text(rect)
        }
        XCTAssertEqual(frame.how, "speaker-view")
        XCTAssertNotNil(diagnostics.dominantTile?["rect"])
        XCTAssertTrue(diagnostics.borderCandidates.isEmpty)
    }

    func testDebugPipelineSixtyFramesWithSyntheticOCR() throws {
        let home = try XCTUnwrap(ProcessInfo.processInfo.environment["CALLRECORDER_HOME"])
        let root = URL(fileURLWithPath: home).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try SpeakerDebugStore(root: root, recordingID: "synthetic")
        let image = try fixture([small], border: true), options = try options(), analyzer = SpeakerTrackerAnalyzer()
        var ocrCalls = 0, images = 0
        let cpu = speakerCPU(), start = speakerTime()
        for index in 0..<60 {
            try autoreleasepool {
                let diagnostics = SpeakerAnalysisDiagnostics(), t = Double(index * 2)
                let frame = try analyzer.analyze(image, options: options, now: t, diagnostics: diagnostics) { _, rect, _ in
                    ocrCalls += 1; return self.text(rect)
                }
                let sample = SpeakerSample(t: t, name: frame.name, conf: frame.confidence, how: frame.how, reason: frame.reason)
                try store.append(sample, metadata: diagnostics.metadata(window: nil, frame: frame)) {
                    images += 1; return try speakerDebugJPEG(image)
                }
            }
        }
        print("synthetic frames=60 ocr_stub_calls=\(ocrCalls) jpeg=\(images) bytes=\(store.bytesWritten) wall=\(speakerTime() - start) cpu_sec=\(speakerCPU() - cpu) cpu_percent_at_2s=\((speakerCPU() - cpu)/120*100)")
        speakerSampleMetrics()
        XCTAssertEqual(ocrCalls, 12); XCTAssertEqual(images, 24)
        XCTAssertFalse(store.imagesExhausted)
    }
    private func options() throws -> SpeakerOptions {
        try SpeakerOptions(["speakers-snap", "--app", "zoom", "--seconds", "1", "--out", "unused"])
    }
    private func fixture(_ rectangles: [CGRect], border: Bool = false, gray: CGFloat = 0.4) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 960, height: 540, bitsPerComponent: 8, bytesPerRow: 960*4,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 0.06, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 960, height: 540))
        for rect in rectangles {
            context.setFillColor(CGColor(gray: gray, alpha: 1)); context.fill(rect)
            if border {
                context.setStrokeColor(CGColor(red: 0.3, green: 0.95, blue: 0.1, alpha: 1))
                context.setLineWidth(4); context.stroke(rect)
            }
        }
        return try XCTUnwrap(context.makeImage())
    }
    private let dominant = CGRect(x: 40, y: 70, width: 880, height: 400)
    private let small = CGRect(x: 24, y: 150, width: 430, height: 330)
    private func text(_ rect: CGRect, confidence: Double = 1) -> [SpeakerText] {
        [SpeakerText(name: "Анна Иванова", confidence: confidence,
                     rect: CGRect(x: rect.minX + 10, y: rect.maxY - 30, width: 180, height: 25))]
    }

    // Геометрия Zoom 1:1: большая плитка ~47%, миниатюра сверху и светлые поля снимка.
    private func portraitSpeakerFixture(video: Bool) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 973, height: 1024, bitsPerComponent: 8, bytesPerRow: 973 * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.translateBy(x: 0, y: 1024); context.scaleBy(x: 1, y: -1)
        context.setFillColor(CGColor(gray: 0.95, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 973, height: 1024))
        context.setFillColor(CGColor(gray: 0.02, alpha: 1)); context.fill(CGRect(x: 30, y: 20, width: 913, height: 962))
        let tile = CGRect(x: 30, y: 108, width: 912, height: 514)
        let path = CGPath(roundedRect: tile, cornerWidth: 10, cornerHeight: 10, transform: nil)
        context.setFillColor(CGColor(gray: 34.0 / 255, alpha: 1)); context.addPath(path); context.fillPath()
        if video {
            context.saveGState(); context.addPath(path); context.clip()
            // Светлый фон, пёстрые области и тёмные участки лица/одежды, без зелёной рамки.
            context.setFillColor(CGColor(red: 0.85, green: 0.82, blue: 0.80, alpha: 1)); context.fill(tile)
            context.setFillColor(CGColor(red: 0.65, green: 0.35, blue: 0.28, alpha: 1))
            context.fillEllipse(in: CGRect(x: 340, y: 170, width: 260, height: 320))
            context.setFillColor(CGColor(red: 0.12, green: 0.16, blue: 0.25, alpha: 1))
            context.fill(CGRect(x: 260, y: 470, width: 420, height: 180))
            context.setFillColor(CGColor(gray: 0.01, alpha: 1)); context.fill(CGRect(x: 410, y: 250, width: 40, height: 20))
            context.restoreGState()
        }
        context.setFillColor(CGColor(gray: 0.5, alpha: 1)); context.fill(CGRect(x: 442, y: 52, width: 88, height: 50))
        // Полупрозрачная чёрная плашка подписи и отдельные кнопки тулбара.
        context.setFillColor(CGColor(gray: 0, alpha: 0.6)); context.fill(CGRect(x: 35, y: 604, width: 60, height: 15))
        for x in stride(from: 50, to: 650, by: 70) {
            context.setFillColor(CGColor(gray: 0.7, alpha: 1)); context.fill(CGRect(x: x, y: 952, width: 12, height: 12))
        }
        return try XCTUnwrap(context.makeImage())
    }

    func testPortraitZoomDarkAndVideoTileBelowHalfOfWindowReadsBottomLeftName() throws {
        for video in [false, true] {
            let image = try portraitSpeakerFixture(video: video), diagnostics = SpeakerAnalysisDiagnostics()
            let tile = try XCTUnwrap(speakerDominantTile(image))
            XCTAssertEqual(tile.rect.minX, 30, accuracy: 10); XCTAssertEqual(tile.rect.minY, 108, accuracy: 10)
            XCTAssertEqual(tile.rect.maxX, 942, accuracy: 10); XCTAssertEqual(tile.rect.maxY, 622, accuracy: 10)
            XCTAssertLessThan(tile.rect.width * tile.rect.height / Double(image.width * image.height), 0.5)
            var calls = 0
            let frame = try SpeakerTrackerAnalyzer().analyze(image, options: options(), now: 0, diagnostics: diagnostics) { _, rect, band in
                calls += 1
                XCTAssertEqual(rect.minX, tile.rect.minX); XCTAssertEqual(rect.maxY, tile.rect.maxY)
                XCTAssertLessThanOrEqual(rect.width, tile.rect.width / 2 + 1)
                XCTAssertLessThanOrEqual(rect.height * band, 48.001)
                return [SpeakerText(name: "Стася", confidence: 0.98,
                    rect: CGRect(x: rect.minX + 8, y: rect.maxY - 14, width: 25, height: 8))]
            }
            XCTAssertEqual(calls, 1); XCTAssertEqual(frame.name, "Стася"); XCTAssertEqual(frame.how, "speaker-view")
            XCTAssertLessThanOrEqual(frame.confidence, 0.4); XCTAssertNotNil(diagnostics.dominantTile)
        }
    }

    func testLargestTileMustBeFourTimesNextAndAtLeastQuarterOfFrame() throws {
        let biggest = CGRect(x: 20, y: 120, width: 600, height: 300)
        let quarter = CGRect(x: 20, y: 120, width: 600, height: 220)
        let belowQuarter = CGRect(x: 20, y: 120, width: 600, height: 200)
        XCTAssertNotNil(try speakerDominantTile(fixture([quarter], gray: 0.13)))
        XCTAssertNil(try speakerDominantTile(fixture([belowQuarter], gray: 0.13)))
        XCTAssertNotNil(try speakerDominantTile(fixture([biggest, CGRect(x: 700, y: 150, width: 150, height: 250)])))
        XCTAssertNil(try speakerDominantTile(fixture([biggest, CGRect(x: 700, y: 150, width: 200, height: 250)])))
    }

    func testSixtyFramesReuseNameWithoutExtendingTTLAndKeepHeartbeat() throws {
        let analyzer = SpeakerTrackerAnalyzer(), image = try fixture([small], border: true), options = try options()
        let root = try XCTUnwrap(ProcessInfo.processInfo.environment["CALLRECORDER_HOME"])
        let dir = URL(fileURLWithPath: root).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var journal = try SpeakerJournal(directory: dir, app: "us.zoom.xos"), calls = 0, hits = 0
        for index in 0..<60 {
            let t = Double(index*2)
            let frame = try analyzer.analyze(image, options: options, now: t) { _, rect, _ in calls += 1; return self.text(rect) }
            if frame.cacheHit { hits += 1; XCTAssertEqual(frame.ocrMS, 0) }
            XCTAssertEqual(frame.name, "Анна Иванова"); XCTAssertEqual(frame.how, "border")
            try journal.append(.init(t: t, name: frame.name, conf: frame.confidence, how: frame.how, reason: frame.reason))
        }
        XCTAssertEqual(calls, 12); XCTAssertEqual(hits, 48)
        try journal.close(); try SpeakerFiles.finalize(in: dir)
        let result = try JSONDecoder().decode(SpeakerDocument.self, from: Data(contentsOf: dir.appendingPathComponent(SpeakerFiles.final)))
        XCTAssertEqual(result.samples.map(\.t), stride(from: 0.0, to: 120, by: 10).map { $0 })
    }

    func testRectToleranceAndLayoutChangesInvalidateCache() throws {
        let analyzer = SpeakerTrackerAnalyzer(), options = try options()
        var calls = 0
        func run(_ rect: CGRect, _ t: Double) throws -> SpeakerFrame {
            try analyzer.analyze(fixture([rect], border: true), options: options, now: t) { _, tile, _ in calls += 1; return self.text(tile) }
        }
        _ = try run(small, 0)
        XCTAssertTrue(try run(small.offsetBy(dx: 7, dy: 5), 2).cacheHit)
        XCTAssertFalse(try run(small.offsetBy(dx: 25, dy: 0), 4).cacheHit)
        XCTAssertEqual(calls, 2)
        analyzer.reset() // сменилось окно при прежней геометрии
        XCTAssertFalse(try run(small.offsetBy(dx: 25, dy: 0), 6).cacheHit)
        XCTAssertEqual(calls, 3)
    }

    func testAmbiguousAndMissingFramesDropCacheWithoutOCR() throws {
        let analyzer = SpeakerTrackerAnalyzer(), options = try options()
        let image = try fixture([small], border: true)
        var calls = 0
        let recognize: (CGImage, CGRect, Double) -> [SpeakerText] = { _, rect, _ in calls += 1; return self.text(rect) }
        _ = try analyzer.analyze(image, options: options, now: 0, recognize: recognize)
        let two = try fixture([small, small.offsetBy(dx: 480, dy: 0)], border: true)
        let ambiguous = try analyzer.analyze(two, options: options, now: 2, recognize: recognize)
        XCTAssertEqual(ambiguous.reason, "ambiguous-borders"); XCTAssertNil(ambiguous.name); XCTAssertEqual(calls, 1)
        _ = try analyzer.analyze(image, options: options, now: 4, recognize: recognize)
        XCTAssertEqual(calls, 2)
        _ = try analyzer.analyze(fixture([]), options: options, now: 6, recognize: recognize)
        _ = try analyzer.analyze(image, options: options, now: 8, recognize: recognize)
        XCTAssertEqual(calls, 3)
    }

    func testErrorsAndEmptyRecognitionAreNotCached() throws {
        let analyzer = SpeakerTrackerAnalyzer(), options = try options(), image = try fixture([small], border: true)
        var calls = 0
        for t in [0.0, 2] {
            let frame = try analyzer.analyze(image, options: options, now: t) { _, _, _ in
                calls += 1; throw NSError(domain: "FakeOCR", code: 1)
            }
            XCTAssertNotNil(frame.error); XCTAssertFalse(frame.cacheHit)
        }
        for t in [4.0, 6] {
            let frame = try analyzer.analyze(image, options: options, now: t) { _, _, _ in calls += 1; return [] }
            XCTAssertNil(frame.name); XCTAssertFalse(frame.cacheHit)
        }
        XCTAssertEqual(calls, 4)
    }

    func testDominantUnborderedTileReadsOnlyBottomLabelAtLowConfidence() throws {
        let analyzer = SpeakerTrackerAnalyzer(), image = try fixture([dominant])
        let tile = try XCTUnwrap(speakerDominantTile(image))
        XCTAssertGreaterThan(tile.rect.width * tile.rect.height, Double(image.width * image.height) * 0.5)
        var calls = 0
        let frame = try analyzer.analyze(image, options: options(), now: 0) { _, rect, band in
            calls += 1; XCTAssertLessThanOrEqual(band * rect.height, 48.001); return self.text(rect)
        }
        XCTAssertEqual(calls, 1); XCTAssertEqual(frame.name, "Анна Иванова")
        XCTAssertEqual(frame.how, "speaker-view"); XCTAssertLessThanOrEqual(frame.confidence, 0.4)
        XCTAssertEqual(frame.reason, "assumed-speaker-view")
    }

    func testGalleryFullWindowSmallTileAndLightSlidesAreNotSpeakerView() throws {
        let analyzer = SpeakerTrackerAnalyzer(), options = try options()
        let images = [try fixture([small, small.offsetBy(dx: 480, dy: 0)]),
                      try fixture([CGRect(x: 0, y: 0, width: 960, height: 540)]),
                      try fixture([CGRect(x: 24, y: 150, width: 300, height: 250)]), try fixture([dominant], gray: 0.95)]
        for image in images {
            XCTAssertNil(try speakerDominantTile(image))
            let frame = try analyzer.analyze(image, options: options, now: 0) { _, _, _ in XCTFail("OCR без плитки"); return [] }
            XCTAssertNil(frame.name); XCTAssertEqual(frame.reason, "no-border")
        }
    }

    func testExplicitScreenShareSkipsDominantTile() throws {
        let analyzer = SpeakerTrackerAnalyzer(), image = try fixture([dominant]), options = try options()
        for title in ["Zoom Meeting — Screen Sharing", "Zoom Meeting — Демонстрация экрана"] {
            let frame = try analyzer.analyze(image, options: options, now: 0, windowTitle: title) { _, _, _ in
                XCTFail("OCR демонстрации экрана"); return []
            }
            XCTAssertEqual(frame.reason, "screen-share"); XCTAssertNil(frame.name)
        }
    }
}
