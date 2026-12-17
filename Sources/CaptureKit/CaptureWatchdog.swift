import Foundation

// Часы и счётчик входных кадров передаются явно, поэтому дедлайны проверяются без железа.
struct CaptureWatchdog {
    enum Failure: String { case noFrames = "нет входных кадров 5 с", rebuilding = "пересборки без кадров более 30 с" }
    private var readyAt: TimeInterval?
    private var readyBaseline: Int64 = 0
    private var recoverySince: TimeInterval?
    private var lastProgressAt: TimeInterval = 0
    private var observedFrames: Int64 = 0

    mutating func start(at now: TimeInterval, frames: Int64) {
        readyAt = now; readyBaseline = frames; observedFrames = frames
        recoverySince = nil; lastProgressAt = now
    }

    mutating func graphReady(at now: TimeInterval, baseline: Int64) {
        readyAt = now
        readyBaseline = baseline
    }

    mutating func graphUnavailable(at now: TimeInterval) {
        readyAt = nil
        if recoverySince == nil { recoverySince = now }
    }

    mutating func check(at now: TimeInterval, frames: Int64) -> Failure? {
        if frames > observedFrames {
            observedFrames = frames
            lastProgressAt = now
            recoverySince = readyAt == nil ? now : nil
        }
        if let recoverySince, now - recoverySince >= 30 { return .rebuilding }
        if let readyAt {
            if frames <= readyBaseline, now - readyAt >= 5 { return .noFrames }
            if frames > readyBaseline, now - lastProgressAt >= 5 { return .noFrames }
        }
        return nil
    }
}
