import CoreGraphics
import Foundation

// Изображение для OCR владеет только пикселями подписи, не backing store полного окна.
struct SpeakerOCRInput {
    let image: CGImage
    let detectorROI: CGRect
    let sourceROI: CGRect
    let sourceSize: CGSize
    let upscale: Double

    func rectInDetector(_ box: CGRect) -> CGRect {
        CGRect(x: detectorROI.minX + box.minX * detectorROI.width,
               y: detectorROI.minY + (1 - box.maxY) * detectorROI.height,
               width: box.width * detectorROI.width, height: box.height * detectorROI.height)
    }

    static func prepare(_ source: CGImage, detectorSize: CGSize, tile: CGRect, band: Double) throws -> Self? {
        guard detectorSize.width > 0, detectorSize.height > 0, band.isFinite, band > 0 else { return nil }
        let bounds = CGRect(origin: .zero, size: detectorSize)
        let requested = CGRect(x: tile.minX, y: tile.maxY - tile.height * band,
            width: tile.width, height: tile.height * band + min(24, tile.height * 0.08)).intersection(bounds)
        guard !requested.isNull, !requested.isEmpty else { return nil }
        let sx = Double(source.width) / detectorSize.width, sy = Double(source.height) / detectorSize.height
        let sourceROI = CGRect(x: requested.minX * sx, y: requested.minY * sy,
            width: requested.width * sx, height: requested.height * sy).integral
            .intersection(CGRect(x: 0, y: 0, width: source.width, height: source.height))
        guard !sourceROI.isEmpty, let cropped = source.cropping(to: sourceROI) else { return nil }
        // Мелкая подпись 6–7 px на детекторном кадре становится 24–28 px.
        // Native/Retina уже содержит часть этого разрешения — повторно увеличивать в 4 раза не нужно.
        let upscale = max(1, 4 / min(sx, sy))
        let width = max(1, Int(ceil(Double(cropped.width) * upscale)))
        let height = max(1, Int(ceil(Double(cropped.height) * upscale)))
        let copy = try speakerResizedCopy(cropped, width: width, height: height)
        return Self(image: copy,
            detectorROI: CGRect(x: sourceROI.minX / sx, y: sourceROI.minY / sy, width: sourceROI.width / sx, height: sourceROI.height / sy),
            sourceROI: sourceROI, sourceSize: CGSize(width: source.width, height: source.height), upscale: upscale)
    }
}

func speakerResizedCopy(_ image: CGImage, width: Int, height: Int, interpolation: CGInterpolationQuality = .high) throws -> CGImage {
    guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
        throw SpeakerProbeError.message("Не создать bitmap подписи")
    }
    context.interpolationQuality = interpolation
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    guard let result = context.makeImage() else { throw SpeakerProbeError.message("Не скопировать подпись") }
    return result
}

func speakerDetectorImage(_ source: CGImage) throws -> CGImage {
    let scale = min(1, 1024 / Double(max(source.width, source.height)))
    if scale == 1 { return source }
    return try speakerResizedCopy(source, width: max(1, Int(Double(source.width) * scale)),
                                 height: max(1, Int(Double(source.height) * scale)), interpolation: .low)
}

func speakerNativeCaptureSize(contentSize: CGSize, pointPixelScale: Double) -> CGSize {
    let scale = pointPixelScale.isFinite && pointPixelScale > 0 ? pointPixelScale : 1
    return CGSize(width: max(1, ceil(contentSize.width * scale)), height: max(1, ceil(contentSize.height * scale)))
}
