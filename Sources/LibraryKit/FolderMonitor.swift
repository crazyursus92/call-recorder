import CoreServices
import Foundation

/// Следит за папками записей через FSEvents (без опроса). Сообщает каталоги записей, где изменились
/// значимые файлы или сам каталог. Служебный `.processing/` и блокировка игнорируются.
public final class FolderMonitor {
    public static let relevantFiles: Set<String> = [
        "processing.json", "transcript.json", "transcript.md", "meta.json", "session.json", "capture.json",
        "mic.m4a", "system.m4a",
    ]
    private var stream: FSEventStreamRef?
    private var roots: [String] = []
    private let queue = DispatchQueue(label: "org.aozhiganov.callrecorder.library.fsevents", qos: .utility)
    private var handler: (Set<URL>) -> Void = { _ in }

    public init() {}
    deinit { stop() }

    public func start(folders: [URL], latency: TimeInterval = 0.4, onChange: @escaping (Set<URL>) -> Void) {
        stop()
        // FSEvents отдаёт реальные пути (/private/var вместо /var): сравниваем по ним.
        roots = folders.compactMap { f in f.path.withCString { realpath($0, nil) }.map { p in defer { free(p) }; return String(cString: p) } }
        guard !roots.isEmpty else { return }
        handler = onChange
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer)
        guard let s = FSEventStreamCreate(nil, { _, info, count, paths, _, _ in
            guard let info else { return }
            let me = Unmanaged<FolderMonitor>.fromOpaque(info).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            me.received(Array(list.prefix(count)))
        }, &context, roots as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, flags) else { return }
        FSEventStreamSetDispatchQueue(s, queue)
        FSEventStreamStart(s)
        stream = s
    }

    public func stop() {
        guard let s = stream else { return }
        FSEventStreamStop(s)
        FSEventStreamInvalidate(s)
        FSEventStreamRelease(s)
        stream = nil
    }

    private func received(_ paths: [String]) {
        let changed = Self.changedDirectories(paths, roots: roots)
        if !changed.isEmpty { handler(changed) }
    }

    /// Чистая логика разбора путей (проверяется тестами).
    static func changedDirectories(_ paths: [String], roots: [String]) -> Set<URL> {
        var out = Set<URL>()
        for path in paths {
            guard let root = roots.first(where: { path == $0 || path.hasPrefix($0 + "/") }), path.count > root.count else { continue }
            let rel = path.dropFirst(root.count + 1).split(separator: "/").map(String.init)
            guard let id = rel.first, MeetingID.isValid(id) else { continue }
            if rel.count == 1 || FolderMonitor.relevantFiles.contains(rel[1]) && rel.count == 2 {
                out.insert(URL(fileURLWithPath: root + "/" + id, isDirectory: true))
            }
        }
        return out
    }
}
