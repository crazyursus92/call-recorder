import Foundation

// Одни и те же пропуски учитываются по счётчику кольца и по host time только один раз.
struct CaptureTimeline {
    private var replacedLoss: Int64 = 0
    private var nextHostTime: Double?

    mutating func advance(_ metadata: AudioRing.Metadata, ticksPerSecond: Double) -> Int64 {
        let loss = max(0, metadata.lostFramesBefore - replacedLoss)
        var hostGap: Int64 = 0
        if let nextHostTime, metadata.hostTime > 0 {
            let gap = Double(metadata.hostTime) / ticksPerSecond - nextHostTime
            if gap > 2 / metadata.rate { hostGap = Int64((gap * 48_000).rounded()) }
        }
        replacedLoss = metadata.lostFramesBefore
        nextHostTime = metadata.hostTime == 0 ? nil : Double(metadata.hostTime) / ticksPerSecond + Double(metadata.frames) / metadata.rate
        return max(loss, hostGap)
    }

    mutating func finish(totalLoss: Int64, untilHostTime: Double?) -> Int64 {
        let loss = max(0, totalLoss - replacedLoss)
        let hostGap: Int64
        if let nextHostTime, let untilHostTime {
            hostGap = Int64((max(0, untilHostTime - nextHostTime) * 48_000).rounded())
        } else { hostGap = 0 }
        replacedLoss = totalLoss
        nextHostTime = nil
        return max(loss, hostGap)
    }
}

struct GraphRetrySchedule {
    private var step = 0
    mutating func nextDelay() -> TimeInterval {
        let delay: TimeInterval = step == 0 ? 0.25 : step == 1 ? 1 : 2
        step = min(step + 1, 2)
        return delay
    }
    mutating func reset() { step = 0 }
}
