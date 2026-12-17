import AVFoundation
import Foundation

/// Две дорожки с общим временем. Время плеера = секунды от `capture.json.started_at` = время в расшифровке.
/// Все вызовы — с главного потока.
public final class DualPlayer {
    private let mic: AVPlayer
    private let system: AVPlayer
    private var observer: Any?
    private var endObserver: NSObjectProtocol?
    public private(set) var duration: Double = 0
    public private(set) var isPlaying = false
    public private(set) var currentTime: Double = 0
    public private(set) var rate: Float = 1
    public var onTime: ((Double) -> Void)?
    public var onDuration: ((Double) -> Void)?
    public var onPlayingChanged: ((Bool) -> Void)?

    public static let rates: [Float] = [1, 1.25, 1.5, 1.75, 2]

    public init(micURL: URL, systemURL: URL) {
        mic = AVPlayer(url: micURL)
        system = AVPlayer(url: systemURL)
        for p in [mic, system] {
            p.automaticallyWaitsToMinimizeStalling = false
            p.currentItem?.audioTimePitchAlgorithm = .timeDomain   // речь на 1–2× без смены тона
        }
        let micAsset = mic.currentItem?.asset, systemAsset = system.currentItem?.asset
        Task { @MainActor [weak self] in
            let a = (try? await micAsset?.load(.duration).seconds) ?? 0
            let b = (try? await systemAsset?.load(.duration).seconds) ?? 0
            let d = max(a.isFinite ? a : 0, b.isFinite ? b : 0)
            self?.duration = d
            self?.onDuration?(d)
        }
        // Периодический наблюдатель срабатывает только пока идёт воспроизведение: в паузе таймеров нет.
        observer = mic.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.1, preferredTimescale: 600), queue: .main) { [weak self] t in
            guard let self, self.isPlaying else { return }
            self.update(t.seconds)
        }
        if let item = mic.currentItem {
            endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.pause()
                self.update(self.duration)
            }
        }
    }

    deinit {
        if let observer { mic.removeTimeObserver(observer) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        mic.pause(); system.pause()
    }

    public var micVolume: Float { get { mic.volume } set { mic.volume = Self.clampVolume(newValue) } }
    public var systemVolume: Float { get { system.volume } set { system.volume = Self.clampVolume(newValue) } }

    public func setRate(_ r: Float) {
        rate = Self.clampRate(r)
        if isPlaying { start() }
    }

    public func play() {
        if duration > 0, currentTime >= duration - 0.05 { seek(to: 0) }
        isPlaying = true
        start()
        onPlayingChanged?(true)
    }

    public func pause() {
        guard isPlaying else { return }
        isPlaying = false
        mic.pause(); system.pause()
        onPlayingChanged?(false)
    }

    public func toggle() { isPlaying ? pause() : play() }

    public func skip(by seconds: Double) { seek(to: currentTime + seconds) }

    public func seek(to t: Double) {
        let target = Self.clampTime(t, duration: duration)
        let time = CMTime(seconds: target, preferredTimescale: 600)
        update(target)
        let group = DispatchGroup()
        for p in [mic, system] {
            group.enter()
            p.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { _ in group.leave() }
        }
        if isPlaying { group.notify(queue: .main) { [weak self] in if self?.isPlaying == true { self?.start() } } }
    }

    /// Общий момент старта по часам хоста: дорожки стартуют синхронно.
    private func start() {
        let host = CMTimeAdd(CMClockGetTime(CMClockGetHostTimeClock()), CMTime(seconds: 0.08, preferredTimescale: 1000))
        for p in [mic, system] { p.setRate(rate, time: .invalid, atHostTime: host) }
    }

    private func update(_ t: Double) {
        currentTime = Self.clampTime(t, duration: duration > 0 ? duration : .infinity)
        onTime?(currentTime)
    }

    public static func clampTime(_ t: Double, duration: Double) -> Double {
        guard t.isFinite else { return 0 }
        return min(max(0, t), duration.isFinite && duration > 0 ? duration : max(0, t))
    }
    public static func clampRate(_ r: Float) -> Float { min(2, max(1, r.isFinite ? r : 1)) }
    public static func clampVolume(_ v: Float) -> Float { min(1, max(0, v.isFinite ? v : 1)) }
}
