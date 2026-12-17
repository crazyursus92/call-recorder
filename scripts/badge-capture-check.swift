// Проверка видимости плашки записи для захвата экрана: CGWindowList, screencapture и ScreenCaptureKit.
// Использование: swift scripts/badge-capture-check.swift <pid> <outDir>. Нужен разблокированный экран
// и право «Запись экрана» у терминала.
import AppKit
import ScreenCaptureKit
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
guard args.count == 3, let pid = Int(args[1]) else { print("usage: <pid> <outDir>"); exit(2) }
let out = URL(fileURLWithPath: args[2], isDirectory: true)

let session = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
if (session["CGSSessionScreenIsLocked"] as? Bool) == true { print("ЭКРАН ЗАБЛОКИРОВАН: снимки будут пустыми, проверка недостоверна") }
print("Право «Запись экрана» у терминала: \(CGPreflightScreenCaptureAccess())")

let windows = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
guard let w = windows.first(where: { ($0[kCGWindowOwnerPID as String] as? Int) == pid
                                     && ($0[kCGWindowLayer as String] as? Int) == Int(CGWindowLevelForKey(.statusWindow)) }),
      let id = w[kCGWindowNumber as String] as? Int,
      let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { print("окно плашки не найдено"); exit(1) }
let bounds = CGRect(x: b["X"]!, y: b["Y"]!, width: b["Width"]!, height: b["Height"]!)
print("Окно плашки #\(id): bounds=\(bounds) sharingState=\(w[kCGWindowSharingState as String] ?? "?") (0 = none)")

func save(_ img: CGImage, _ name: String) {
    let url = out.appendingPathComponent(name)
    let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(d, img, nil); CGImageDestinationFinalize(d)
    print("  сохранено: \(url.path)")
}

/// Средняя «краснота» области точки REC: >0 — красная точка попала в снимок.
func redness(_ img: CGImage, crop: CGRect) -> Double {
    guard let c = img.cropping(to: crop), let data = c.dataProvider?.data as Data? else { return -1 }
    let bpp = c.bitsPerPixel / 8, row = c.bytesPerRow
    var red = 0
    for y in 0..<c.height { for x in 0..<c.width {
        let p = y * row + x * bpp
        // BGRA или RGBA — красный канал заметно больше двух других в любом порядке байт
        let ch = [Int(data[p]), Int(data[p + 1]), Int(data[p + 2])]
        if ch.max()! > 150 && ch.max()! - ch.min()! > 90 && (ch[0] == ch.max()! || ch[2] == ch.max()!) && ch[1] < 120 { red += 1 }
    } }
    return Double(red) / Double(max(1, c.width * c.height))
}

// 1. screencapture всего экрана (то же, что ⌘⇧3).
let shot = out.appendingPathComponent("screencapture.png")
let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture"); p.arguments = ["-x", shot.path]
try p.run(); p.waitUntilExit()
let scale = NSScreen.screens.first?.backingScaleFactor ?? 2
// Точка REC — в верхних 40 pt вертикальной плашки (координаты CG: y сверху).
let crop = CGRect(x: bounds.minX * scale, y: bounds.minY * scale, width: bounds.width * scale, height: min(40, bounds.height) * scale)
if let src = CGImageSourceCreateWithURL(shot as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) {
    print("screencapture -x: доля красных пикселей у точки REC = \(String(format: "%.3f", redness(img, crop: crop)))")
    if let c = img.cropping(to: bounds.applying(CGAffineTransform(scaleX: scale, y: scale)).insetBy(dx: -40, dy: -40)) { save(c, "screencapture-crop.png") }
}
// 2. screencapture одного окна (-l).
let p2 = Process(); p2.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
p2.arguments = ["-x", "-l", String(id), out.appendingPathComponent("window.png").path]
try p2.run(); p2.waitUntilExit()
print("screencapture -l \(id): код \(p2.terminationStatus) (не 0 — окно захватить нельзя)")

// 3. ScreenCaptureKit: попадает ли окно в SCShareableContent и в снимок дисплея.
let sem = DispatchSemaphore(value: 0)
Task {
    defer { sem.signal() }
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let listed = content.windows.contains { Int($0.windowID) == id }
        print("ScreenCaptureKit: окно в списке SCShareableContent = \(listed)")
        guard let display = content.displays.first(where: { $0.frame.contains(CGPoint(x: bounds.midX, y: bounds.midY)) })
                ?? content.displays.first else { print("ScreenCaptureKit: дисплеев нет"); return }
        let cfg = SCStreamConfiguration()
        cfg.width = Int(display.frame.width * scale); cfg.height = Int(display.frame.height * scale)
        let img = try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(display: display, excludingWindows: []), configuration: cfg)
        let local = crop.offsetBy(dx: -display.frame.minX * scale, dy: -display.frame.minY * scale)
        print("ScreenCaptureKit (дисплей): доля красных пикселей у точки REC = \(String(format: "%.3f", redness(img, crop: local)))")
        if let c = img.cropping(to: local.insetBy(dx: -40, dy: -40)) { save(c, "sck-crop.png") }
    } catch { print("ScreenCaptureKit: ошибка \(error.localizedDescription)") }
}
sem.wait()
print("Пиксели > 0.01 означают, что точка REC видна в захвате. Посмотрите и *-crop.png глазами.")
