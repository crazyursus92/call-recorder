import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

final class SpeakerAnalysisDiagnostics {
    var borderCandidates: [[String: Any]] = []
    var dominantTile: [String: Any]?
    var dominantReason = "not-analyzed"
    var rawOCRCandidates: [[String: Any]]?
    var ocrInputs: [[String: Any]] = []
    func metadata(window: [String: Any]?, frame: SpeakerFrame?) -> [String: Any] {
        ["window": window as Any? ?? NSNull(),
         "coordinate_space": "image-pixels; window.frame is desktop-points",
         "border_candidates": borderCandidates,
         "border_candidate_stage": "connected-components-after-hsv-filter",
         "dominant_tile": dominantTile as Any? ?? NSNull(), "dominant_reason": dominantReason,
         "ocr_candidates": rawOCRCandidates ?? (frame?.tiles ?? []).flatMap { $0["texts"] as? [[String: Any]] ?? [] },
         "ocr_inputs": ocrInputs,
         "ocr_cached": frame?.cacheHit ?? false, "ocr_error": frame?.error as Any? ?? NSNull(),
         "tiles": frame?.tiles ?? [], "detect_ms": frame?.detectMS ?? 0, "ocr_ms": frame?.ocrMS ?? 0]
    }
}

func speakerDebugJPEG(_ image: CGImage) throws -> Data {
    let scale = min(1, 1024 / Double(max(image.width, image.height)))
    let resized: CGImage
    if scale < 1 {
        let width = max(1, Int(Double(image.width) * scale)), height = max(1, Int(Double(image.height) * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw SpeakerProbeError.message("Не создать JPEG bitmap")
        }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let result = context.makeImage() else { throw SpeakerProbeError.message("Не уменьшить снимок") }
        resized = result
    } else { resized = image }
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
        throw SpeakerProbeError.message("Не создать JPEG")
    }
    CGImageDestinationAddImage(destination, resized, [kCGImageDestinationLossyCompressionQuality: 0.6] as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { throw SpeakerProbeError.message("Не записать JPEG") }
    return data as Data
}
