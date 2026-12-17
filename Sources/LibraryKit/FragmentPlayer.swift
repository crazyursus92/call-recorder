import AVFoundation

/// Короткое прослушивание фрагмента одной дорожки (`system.m4a`): характерная речь говорящего или образец голоса.
/// Работает с главного потока. Одновременно звучит один фрагмент: новый вызов останавливает прежний.
public final class FragmentPlayer {
    private var player: AVPlayer?
    private var boundary: Any?
    private var endObserver: NSObjectProtocol?
    public private(set) var currentKey: String?
    public var onChanged: (() -> Void)?

    public init() {}

    /// Фрагмент в пределах файла: начало не раньше нуля, длина не меньше 0,3 с.
    public static func window(start: Double, end: Double, duration: Double?) -> (Double, Double)? {
        guard start.isFinite, end.isFinite, end > start else { return nil }
        var a = max(0, start), b = end
        if let d = duration, d > 0 { b = min(b, d); a = min(a, max(0, d - 0.3)) }
        return b - a >= 0.3 ? (a, b) : nil
    }

    public func play(key: String, url: URL, start: Double, end: Double) {
        stop()
        let item = AVPlayerItem(url: url)
        let duration = item.asset.duration.seconds
        guard let (a, b) = Self.window(start: start, end: end, duration: duration.isFinite ? duration : nil) else { return }
        let p = AVPlayer(playerItem: item)
        let tolerance = CMTime.zero
        let begin = CMTime(seconds: a, preferredTimescale: 600)
        player = p
        currentKey = key
        boundary = p.addBoundaryTimeObserver(forTimes: [NSValue(time: CMTime(seconds: b, preferredTimescale: 600))], queue: .main) { [weak self] in
            self?.stop()
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in self?.stop() }
        p.seek(to: begin, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak p] _ in p?.play() }
        onChanged?()
    }

    public func stop() {
        guard player != nil else { return }
        if let b = boundary { player?.removeTimeObserver(b) }
        if let o = endObserver { NotificationCenter.default.removeObserver(o) }
        player?.pause()
        player = nil; boundary = nil; endObserver = nil; currentKey = nil
        onChanged?()
    }
}
