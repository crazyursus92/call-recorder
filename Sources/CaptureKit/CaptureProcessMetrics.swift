import Darwin
import Foundation

// Включается только для замеров: CALLRECORDER_METRICS=1.
public final class CaptureProcessMetrics {
    private let started = ProcessInfo.processInfo.systemUptime
    private var lastTime = ProcessInfo.processInfo.systemUptime
    private var lastCPU: Double = 0
    private var timer: DispatchSourceTimer?

    public static func fromEnvironment() -> CaptureProcessMetrics? {
        guard ProcessInfo.processInfo.environment["CALLRECORDER_METRICS"] == "1" else { return nil }
        let requested = Double(ProcessInfo.processInfo.environment["CALLRECORDER_METRICS_INTERVAL"] ?? "60") ?? 60
        return CaptureProcessMetrics(interval: requested.isFinite && requested >= 1 ? min(requested, 3600) : 60)
    }

    public init(interval: TimeInterval = 60) {
        lastCPU = Self.cpuTime()
        let interval = interval.isFinite && interval > 0 ? interval : 60
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in self?.sample() }
        self.timer = timer
        timer.resume()
    }

    deinit { timer?.cancel() }

    private static func cpuTime() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
    }

    public func sample() {
        let cpu = Self.cpuTime()
        let now = ProcessInfo.processInfo.systemUptime
        let percent = 100 * (cpu - lastCPU) / max(0.001, now - lastTime)
        var info = task_vm_info_data_t()
        let capacity = MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(capacity)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        if status == KERN_SUCCESS {
            print(String(format: "Метрики: %.2f с; CPU %.2f%%; CPU всего %.4f с; phys_footprint %.2f МиБ; пик footprint %.2f МиБ; RSS %.2f МиБ",
                now - started, percent, cpu, Double(info.phys_footprint) / 1_048_576,
                Double(info.ledger_phys_footprint_peak) / 1_048_576, Double(info.resident_size) / 1_048_576))
        } else {
            print(String(format: "Метрики: %.2f с; CPU %.2f%%; CPU всего %.4f с; task_info: %d", now - started, percent, cpu, status))
        }
        lastCPU = cpu
        lastTime = now
        fflush(stdout)
    }
}
