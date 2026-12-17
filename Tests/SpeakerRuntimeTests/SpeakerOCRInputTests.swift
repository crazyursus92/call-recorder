import CoreGraphics
import Foundation
import XCTest
@testable import SpeakerRuntime

final class SpeakerOCRInputTests: XCTestCase {
    private func image(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(gray: 0.13, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }
    private let detectorSize = CGSize(width: 973, height: 1024)
    private let labelTile = CGRect(x: 32, y: 107, width: 454, height: 512)

    func testJPEGCaptionUpscalesSevenPixelTextToTwentyEight() throws {
        let input = try XCTUnwrap(SpeakerOCRInput.prepare(image(width: 973, height: 1024), detectorSize: detectorSize,
            tile: labelTile, band: 48 / labelTile.height))
        XCTAssertEqual(input.sourceROI, CGRect(x: 32, y: 571, width: 454, height: 72))
        XCTAssertEqual(input.upscale, 4)
        XCTAssertEqual(input.image.width, 1816); XCTAssertEqual(input.image.height, 288)
        XCTAssertEqual(7 * input.upscale, 28)
        XCTAssertEqual(input.rectInDetector(CGRect(x: 0, y: 0, width: 1, height: 1)), input.detectorROI)
        let topLeft = input.rectInDetector(CGRect(x: 0, y: 0.75, width: 0.5, height: 0.25))
        XCTAssertEqual(topLeft, CGRect(x: 32, y: 571, width: 227, height: 18))
    }

    func testNativeRetinaCoordinatesAndScaleDoNotMultiplyResolutionTwice() throws {
        let source = try image(width: 3360, height: 3536)
        let input = try XCTUnwrap(SpeakerOCRInput.prepare(source, detectorSize: detectorSize, tile: labelTile, band: 48 / labelTile.height))
        XCTAssertEqual(input.sourceSize, CGSize(width: 3360, height: 3536))
        XCTAssertEqual(input.sourceROI.minX, labelTile.minX * 3360 / 973, accuracy: 1)
        XCTAssertEqual(input.sourceROI.minY, 571 * 3536 / 1024, accuracy: 1)
        XCTAssertEqual(input.detectorROI.minX, 32, accuracy: 1)
        XCTAssertLessThan(input.upscale, 1.2); XCTAssertGreaterThan(input.upscale, 1)
        XCTAssertGreaterThanOrEqual(input.image.width, 1816); XCTAssertLessThan(input.image.width, 1825)
        XCTAssertGreaterThanOrEqual(input.image.height, 288); XCTAssertLessThan(input.image.height, 295)
        let detector = try speakerDetectorImage(source)
        XCTAssertEqual(detector.width, 973); XCTAssertEqual(detector.height, 1024)
    }

    func testClippingAtImageBoundaryAndEmptyCrop() throws {
        let source = try image(width: 400, height: 200)
        let input = try XCTUnwrap(SpeakerOCRInput.prepare(source, detectorSize: CGSize(width: 200, height: 100),
            tile: CGRect(x: -10, y: 10, width: 70, height: 90), band: 0.2))
        XCTAssertEqual(input.sourceROI.minX, 0); XCTAssertEqual(input.sourceROI.maxY, 200)
        XCTAssertEqual(input.detectorROI.maxY, 100)
        XCTAssertNil(try SpeakerOCRInput.prepare(source, detectorSize: .zero, tile: labelTile, band: 0.2))
        XCTAssertNil(try SpeakerOCRInput.prepare(source, detectorSize: detectorSize, tile: labelTile, band: 0))
        XCTAssertNil(try SpeakerOCRInput.prepare(source, detectorSize: detectorSize,
            tile: CGRect(x: 2000, y: 2000, width: 20, height: 20), band: 0.2))
    }

    func testNativeCaptureUsesContentPointsAndScreenScale() {
        XCTAssertEqual(speakerNativeCaptureSize(contentSize: CGSize(width: 1680, height: 1768), pointPixelScale: 2),
                       CGSize(width: 3360, height: 3536))
        XCTAssertEqual(speakerNativeCaptureSize(contentSize: CGSize(width: 1680, height: 1768), pointPixelScale: 1),
                       CGSize(width: 1680, height: 1768))
        XCTAssertEqual(speakerNativeCaptureSize(contentSize: CGSize(width: 800, height: 600), pointPixelScale: .nan),
                       CGSize(width: 800, height: 600))
    }

    func testPreparedCaptionDoesNotKeepNativeBackingStoreAlive() throws {
        final class Released { var value = false }
        let released = Released()
        var source: CGImage? = try {
            let size = 2000 * 2000 * 4, bytes = try XCTUnwrap(calloc(1, size))
            let info = Unmanaged.passRetained(released).toOpaque()
            let provider = try XCTUnwrap(CGDataProvider(dataInfo: info, data: bytes, size: size) { info, data, _ in
                free(UnsafeMutableRawPointer(mutating: data))
                Unmanaged<Released>.fromOpaque(info!).takeRetainedValue().value = true
            })
            return try XCTUnwrap(CGImage(width: 2000, height: 2000, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 8000,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        }()
        let input = try autoreleasepool {
            try XCTUnwrap(SpeakerOCRInput.prepare(source!, detectorSize: detectorSize, tile: labelTile, band: 48 / labelTile.height))
        }
        source = nil
        XCTAssertTrue(released.value, "OCR-кроп не должен удерживать все пиксели окна")
        XCTAssertGreaterThan(input.image.width, 0)
    }

    func testVisionRequestAcceptsSmallTextWithoutLanguageCorrection() throws {
        let options = try SpeakerOptions(["speakers-snap", "--app", "zoom", "--seconds", "1", "--out", "unused"])
        let ocr = try SpeakerOCR(options: options)
        XCTAssertEqual(ocr.request.minimumTextHeight, 0)
        XCTAssertFalse(ocr.request.usesLanguageCorrection)
    }

    func testSixtyNativePreparationsMeasureBoundedCaptionPipeline() throws {
        let source = try image(width: 3360, height: 3536), cpu = speakerCPU(), start = speakerTime()
        for _ in 0..<60 {
            try autoreleasepool {
                let detector = try speakerDetectorImage(source)
                let input = try XCTUnwrap(SpeakerOCRInput.prepare(source, detectorSize: CGSize(width: detector.width, height: detector.height),
                    tile: labelTile, band: 48 / labelTile.height))
                XCTAssertLessThan(input.image.width * input.image.height, 600_000)
            }
        }
        print("native_preparations=60 source=3360x3536 wall=\(speakerTime()-start) cpu_sec=\(speakerCPU()-cpu) cpu_percent_at_2s=\((speakerCPU()-cpu)/120*100)")
        speakerSampleMetrics()
    }
}
