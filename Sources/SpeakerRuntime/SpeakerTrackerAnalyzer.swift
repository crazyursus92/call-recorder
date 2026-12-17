import CoreGraphics
import Foundation

// Кеш хранит только последнее успешное имя; hits не продлевают десятисекундный срок.
final class SpeakerTrackerAnalyzer {
    private struct Cached {
        let rect: CGRect
        let imageSize: CGSize
        let recognizedAt: Double
        let frame: SpeakerFrame
    }
    private var cached: Cached?
    func reset() { cached = nil }

    func analyze(_ image: CGImage, options: SpeakerOptions, now: Double, windowTitle: String = "",
                 diagnostics: SpeakerAnalysisDiagnostics? = nil,
                 recognize: (CGImage, CGRect, Double) throws -> [SpeakerText]) throws -> SpeakerFrame {
        let start = speakerTime()
        let tiles = try speakerBorderTiles(image, options: options, diagnostics: diagnostics)
        let dominant = diagnostics != nil ? try speakerDominantTile(image) : nil
        if let dominant { diagnostics?.dominantTile = ["rect": speakerRect(dominant.rect), "score": dominant.score] }
        diagnostics?.dominantReason = Self.screenShareTitle(windowTitle) ? "screen-share-title" : dominant == nil ? "no-unique-dominant-tile" : "candidate"
        let size = CGSize(width: image.width, height: image.height)
        if tiles.count == 1 {
            let rect = tiles[0].rect
            if let cached, cached.imageSize == size, now >= cached.recognizedAt, now - cached.recognizedAt < 10,
               Self.sameRect(rect, cached.rect) {
                var result = cached.frame
                result.cacheHit = true; result.ocrMS = 0; result.reason = "cached-border-label"
                result.detectMS = (speakerTime() - start) * 1000
                result.tiles[0]["rect"] = speakerRect(rect)
                result.tiles[0]["dominant_hue"] = tiles[0].hue as Any? ?? NSNull()
                return result
            }
            reset()
            var result = speakerReadTiles(image, tiles: tiles, options: options, how: "border", recognize: recognize)
            result.detectMS = (speakerTime() - start) * 1000 - result.ocrMS
            if result.name != nil, result.error == nil {
                cached = Cached(rect: rect, imageSize: size, recognizedAt: now, frame: result)
            }
            return result
        }
        reset()
        var result = SpeakerFrame(reason: tiles.isEmpty ? "no-border" : "ambiguous-borders")
        result.tiles = tiles.map { ["rect": speakerRect($0.rect), "dominant_hue": $0.hue as Any? ?? NSNull()] }
        if tiles.isEmpty, options.app == "zoom" {
            if Self.screenShareTitle(windowTitle) { result.reason = "screen-share" }
            else if let tile = diagnostics != nil ? dominant : try speakerDominantTile(image) {
                result = speakerReadTiles(image, tiles: [tile], options: options, how: "speaker-view") {
                    // В режиме докладчика подпись слева снизу; правая часть может содержать UI.
                    let label = CGRect(x: $1.minX, y: $1.minY, width: min($1.width, max(240, $1.width / 2)), height: $1.height)
                    return try recognize($0, label, min($2, 48 / label.height))
                }
            }
        }
        result.detectMS = (speakerTime() - start) * 1000 - result.ocrMS
        return result
    }

    private static func sameRect(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.minX - rhs.minX) <= rhs.width * 0.03 && abs(lhs.minY - rhs.minY) <= rhs.height * 0.03
            && abs(lhs.width - rhs.width) <= rhs.width * 0.03 && abs(lhs.height - rhs.height) <= rhs.height * 0.03
    }
    static func screenShareTitle(_ title: String) -> Bool {
        let value = title.lowercased()
        return ["screen sharing", "shared screen", "screen share", "you are viewing",
                "демонстрация экрана", "демонстрация рабочего стола"].contains(where: value.contains)
    }
}

// Консервативная геометрия Zoom: прямоугольная область внутри тёмных полей/разделителей.
// Полное окно не считается плиткой. Светлый документ/слайд отклоняется как вероятная демонстрация.
func speakerDominantTile(_ image: CGImage) throws -> SpeakerTile? {
    let scale = min(1, 192 / Double(max(image.width, image.height)))
    let width = max(1, Int(Double(image.width) * scale)), height = max(1, Int(Double(image.height) * scale))
    guard width >= 32, height >= 24 else { return nil }
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    let rendered = bytes.withUnsafeMutableBytes { raw -> Bool in
        guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
    }
    guard rendered else { throw SpeakerProbeError.message("Не создать bitmap плитки докладчика") }
    // У снимка могут быть светлые поля/тень WindowServer. Ограничиваем их по чёрному
    // каркасу окна, только если он охватывает почти весь кадр (не по тёмному лицу в видео).
    var windowLeft = width, windowRight = -1, windowTop = height, windowBottom = -1
    for i in 0..<(width * height) where max(bytes[4*i], bytes[4*i+1], bytes[4*i+2]) < 24 {
        windowLeft = min(windowLeft, i % width); windowRight = max(windowRight, i % width)
        windowTop = min(windowTop, i / width); windowBottom = max(windowBottom, i / width)
    }
    if windowRight - windowLeft + 1 < width * 4 / 5 || windowBottom - windowTop + 1 < height * 4 / 5 {
        windowLeft = 0; windowRight = width - 1; windowTop = 0; windowBottom = height - 1
    }
    let windowArea = (windowRight - windowLeft + 1) * (windowBottom - windowTop + 1)
    var mask = [UInt8](repeating: 0, count: width * height)
    for i in mask.indices {
        guard (windowLeft...windowRight).contains(i % width), (windowTop...windowBottom).contains(i / width) else { continue }
        let rgb = (Int(bytes[4*i]), Int(bytes[4*i+1]), Int(bytes[4*i+2]))
        let high = max(rgb.0, rgb.1, rgb.2), low = min(rgb.0, rgb.1, rgb.2)
        // Zoom без камеры: #222 на почти чёрном фоне, тоже полноценная плитка.
        if high >= 24 || high - low > 20 { mask[i] = 1 }
    }
    // После уменьшения миниатюра может соединиться с большой плиткой мостиком в 1 px.
    // Открытие 3×3 убирает такие мостики, сохраняя исходные границы прямоугольников.
    var opened = [UInt8](repeating: 0, count: mask.count)
    for y in 1..<(height-1) {
        for x in 1..<(width-1) {
            var solid = true
            for dy in -1...1 {
                for dx in -1...1 where mask[(y+dy)*width+x+dx] == 0 { solid = false }
            }
            if solid {
                for dy in -1...1 { for dx in -1...1 { opened[(y+dy)*width+x+dx] = 1 } }
            }
        }
    }
    mask = opened
    var visited = [Bool](repeating: false, count: mask.count), queue: [Int] = []
    var candidates: [(tile: SpeakerTile, area: Int, whiteFraction: Double, colorFraction: Double)] = []
    for start in mask.indices where mask[start] == 1 && !visited[start] {
        queue.removeAll(keepingCapacity: true); queue.append(start); visited[start] = true
        var offset = 0, left = width, right = 0, top = height, bottom = 0, white = 0, colored = 0
        while offset < queue.count {
            let i = queue[offset], x = i % width, y = i / width; offset += 1
            left = min(left, x); right = max(right, x); top = min(top, y); bottom = max(bottom, y)
            let high = max(bytes[4*i], bytes[4*i+1], bytes[4*i+2]), low = min(bytes[4*i], bytes[4*i+1], bytes[4*i+2])
            if low > 210, high - low < 25 { white += 1 }
            if high - low >= 25 { colored += 1 }
            for neighbor in [x > 0 ? i-1 : -1, x+1 < width ? i+1 : -1, y > 0 ? i-width : -1, y+1 < height ? i+width : -1] {
                if neighbor >= 0, mask[neighbor] == 1, !visited[neighbor] { visited[neighbor] = true; queue.append(neighbor) }
            }
        }
        let w = right-left+1, h = bottom-top+1, area = w*h
        let insets = [left >= windowLeft+2, right <= windowRight-2, top >= windowTop+2, bottom <= windowBottom-2].filter { $0 }.count
        // Малые плитки тоже участвуют в сравнении размеров: две крупные — это галерея.
        guard w >= 8, h >= 6, Double(area)/Double(windowArea) < 0.94, insets >= 2,
              Double(queue.count)/Double(area) > 0.65 else { continue }
        let band = 2
        let topHits = (left...right).filter { x in (top...min(bottom, top+band)).contains { mask[$0*width+x] == 1 } }.count
        let bottomHits = (left...right).filter { x in (max(top,bottom-band)...bottom).contains { mask[$0*width+x] == 1 } }.count
        let leftHits = (top...bottom).filter { y in (left...min(right,left+band)).contains { mask[y*width+$0] == 1 } }.count
        let rightHits = (top...bottom).filter { y in (max(left,right-band)...right).contains { mask[y*width+$0] == 1 } }.count
        guard [Double(topHits)/Double(w), Double(bottomHits)/Double(w), Double(leftHits)/Double(h), Double(rightHits)/Double(h)].allSatisfy({ $0 >= 0.65 }) else { continue }
        let sx = Double(image.width)/Double(width), sy = Double(image.height)/Double(height)
        let tile = SpeakerTile(rect: CGRect(x: Double(left)*sx, y: Double(top)*sy, width: Double(w)*sx, height: Double(h)*sy), score: 0.4)
        candidates.append((tile, area, Double(white)/Double(area), Double(colored)/Double(area)))
    }
    candidates.sort { $0.area > $1.area }
    guard let largest = candidates.first, Double(largest.area)/Double(width*height) >= 0.25,
          // Белый документ отклоняем, но светлый фон видео с крупным цветным объектом допустим.
          largest.whiteFraction < 0.6 || largest.colorFraction >= 0.15,
          candidates.count < 2 || largest.area >= candidates[1].area * 4 else { return nil }
    return largest.tile
}
