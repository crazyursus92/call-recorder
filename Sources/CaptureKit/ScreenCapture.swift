import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import os
@preconcurrency import ScreenCaptureKit

/// Запись экрана рядом со звуком встречи (настройка «Записывать экран», по умолчанию выключена).
/// Только видео основного дисплея: звук пишет `CallCapture`, синхронизация — по времени начала.
public protocol ScreenRecordingPort: AnyObject {
    /// Начать запись асинхронно; ошибка приходит в `onFailure`, звук от неё не зависит.
    func start()
    /// Остановить и дописать файл. Блокирует вызывающий поток (вызывать не с главного), не дольше `timeout`.
    func stopAndWait(timeout: TimeInterval)
    var onFailure: ((String) -> Void)? { get set }
}

/// Параметры видео: небольшая частота кадров и ограниченный размер, чтобы час встречи занимал сотни мегабайт, а не гигабайты.
public enum ScreenRecordingPlan {
    public static let filename = "screen.mov"
    public static let framesPerSecond = 5
    public static let maxWidth = 1920
    public static let bitsPerSecond = 1_200_000

    /// Файл для очередного куска видео в папке записи: `screen.mov`, если экран в этой записи ещё не писали,
    /// иначе `screen-2.mov`, `screen-3.mov`… (экран выключили и снова включили с плашки).
    public static func file(in directory: URL, exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> URL {
        let first = directory.appendingPathComponent(filename)
        guard exists(first) else { return first }
        var n = 2
        while exists(directory.appendingPathComponent("screen-\(n).mov")) { n += 1 }
        return directory.appendingPathComponent("screen-\(n).mov")
    }

    /// Размер кадра: исходные пропорции, ширина не больше `maxWidth`, обе стороны чётные (H.264).
    public static func size(display width: Int, _ height: Int, maxWidth: Int = maxWidth) -> (width: Int, height: Int) {
        guard width > 0, height > 0 else { return (2, 2) }
        let scale = min(1, Double(maxWidth) / Double(width))
        func even(_ v: Double) -> Int { max(2, Int(v.rounded(.down)) & ~1) }
        return (even(Double(width) * scale), even(Double(height) * scale))
    }
}

@available(macOS 14.2, *)
public final class ScreenRecorder: NSObject, ScreenRecordingPort, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public var onFailure: ((String) -> Void)?
    private let url: URL
    private let queue = DispatchQueue(label: "callrecorder.screen", qos: .userInitiated)
    private let log = Logger(subsystem: "org.aozhiganov.callrecorder", category: "screen")
    private var stream: SCStream?
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var sessionStarted = false
    private var stopped = false
    private let started = DispatchGroup()

    public init(directory: URL) {
        url = directory.appendingPathComponent(ScreenRecordingPlan.filename)
        super.init()
    }

    /// Писать в указанный файл (см. `ScreenRecordingPlan.file(in:)`).
    public init(file: URL) {
        url = file
        super.init()
    }

    public func start() {
        started.enter()
        Task.detached { [self] in
            defer { started.leave() }
            do { try await begin() } catch { fail("Запись экрана не началась: \(error.localizedDescription)") }
        }
    }

    private func begin() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let main = CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == main }) ?? content.displays.first else {
            throw CaptureError.invalid("Нет дисплея для записи")
        }
        // Свои окна (плашка записи, Библиотека) в видео не нужны.
        let own = content.applications.filter { $0.processID == getpid() || $0.bundleIdentifier == Bundle.main.bundleIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
        let mode = CGDisplayCopyDisplayMode(main)
        let size = ScreenRecordingPlan.size(display: mode?.pixelWidth ?? display.width, mode?.pixelHeight ?? display.height)
        let config = SCStreamConfiguration()
        config.width = size.width
        config.height = size.height
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(ScreenRecordingPlan.framesPerSecond))
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.showsCursor = true
        config.capturesAudio = false
        config.queueDepth = 6

        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        // Фрагменты: при сбое приложения уже записанное остаётся читаемым.
        writer.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: size.width,
            AVVideoHeightKey: size.height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: ScreenRecordingPlan.bitsPerSecond,
                AVVideoMaxKeyFrameIntervalKey: ScreenRecordingPlan.framesPerSecond * 10,
                AVVideoAllowFrameReorderingKey: false,
            ],
        ])
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { throw CaptureError.invalid("Не удалось подготовить файл видео") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CaptureError.invalid("Не удалось начать файл видео") }

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        queue.sync {
            self.writer = writer
            self.input = input
            self.stream = stream
        }
        if queue.sync(execute: { stopped }) { return }
        try await stream.startCapture()
        log.notice("screen recording started \(size.width, privacy: .public)x\(size.height, privacy: .public)")
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !stopped, let writer, let input, sample.isValid, Self.isComplete(sample) else { return }
        if !sessionStarted {
            writer.startSession(atSourceTime: sample.presentationTimeStamp)
            sessionStarted = true
        }
        if input.isReadyForMoreMediaData { input.append(sample) }
    }

    /// Кадры без нового изображения (экран не менялся) пропускаем.
    private static func isComplete(_ sample: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, let status = SCFrameStatus(rawValue: raw) else { return false }
        return status == .complete
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        fail("Запись экрана прервалась: \(error.localizedDescription)")
    }

    public func stopAndWait(timeout: TimeInterval = 10) {
        _ = started.wait(timeout: .now() + timeout)
        let (stream, writer, input, hasFrames): (SCStream?, AVAssetWriter?, AVAssetWriterInput?, Bool) = queue.sync {
            stopped = true
            return (self.stream, self.writer, self.input, sessionStarted)
        }
        let done = DispatchSemaphore(value: 0)
        if let stream {
            Task.detached { try? await stream.stopCapture(); done.signal() }
            _ = done.wait(timeout: .now() + timeout)
        }
        guard let writer, writer.status == .writing else { return }
        guard hasFrames else {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            return
        }
        input?.markAsFinished()
        writer.finishWriting { done.signal() }
        _ = done.wait(timeout: .now() + timeout)
        log.notice("screen recording finished status=\(writer.status.rawValue, privacy: .public)")
    }

    private func fail(_ message: String) {
        log.error("\(message, privacy: .public)")
        onFailure?(message)
    }
}
