import AppKit
import LibraryKit
import SwiftUI

/// Загрузка готовых аудиофайлов: по одному, в фоне. Обработку готовой записи ведёт очередь основного приложения.
@MainActor
final class ImportCenter: ObservableObject {
    struct Running: Equatable { var name: String; var left: Int; var fraction: Double }

    @Published private(set) var running: Running?
    @Published var problem: String?

    private var queue: [URL] = []
    private var work: Task<Void, Never>?

    func choose(for model: LibraryModel) {
        add(SystemActions.current.audioFiles(), to: model)
    }

    func add(_ files: [URL], to model: LibraryModel) {
        let files = files.filter(\.isFileURL)
        guard !files.isEmpty else { return }
        problem = nil
        queue += files
        guard work == nil else { running?.left = queue.count; return }
        work = Task { [weak self, weak model] in
            var first = true
            while let self, let model, !Task.isCancelled, !self.queue.isEmpty {
                let file = self.queue.removeFirst()
                if first { AudioImporter.removeLeftovers(in: model.folders.current) }
                await self.load(file, into: model, select: first)
                first = false
            }
            self?.running = nil
            self?.work = nil
        }
    }

    func cancel() {
        queue = []
        work?.cancel()
    }

    private func load(_ file: URL, into model: LibraryModel, select: Bool) async {
        running = Running(name: file.lastPathComponent, left: queue.count, fraction: 0)
        let folder = model.folders.current
        // Доли чаще процента не нужны: каждое обновление перерисовывает окно.
        let percent = Percent()
        let job = Task.detached(priority: .userInitiated) {
            try await AudioImporter.run(file, into: folder) { value in
                guard percent.changed(to: value) else { return }
                Task { @MainActor [weak self] in self?.running?.fraction = value }
            }
        }
        do {
            let directory = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
            model.imported(directory, select: select)
        } catch is CancellationError {
        } catch {
            let text = (error as? AudioImporter.Failure)?.message ?? error.localizedDescription
            problem = [problem, "«\(file.lastPathComponent)»: \(text)"].compactMap { $0 }.joined(separator: "\n")
        }
    }

    private final class Percent: @unchecked Sendable {
        private var last = -1   // пишет только поток преобразования
        func changed(to value: Double) -> Bool {
            let next = Int(value * 100)
            defer { last = next }
            return next != last
        }
    }
}

/// Ход загрузки и ошибки под строкой поиска.
struct ImportStatus: View {
    @ObservedObject var center: ImportCenter

    var body: some View {
        if let running = center.running {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Загружаю «\(running.name)»" + (running.left > 0 ? ", ещё \(running.left)" : ""))
                        .font(.caption).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 6)
                    Button("Отменить") { center.cancel() }.controlSize(.small)
                }
                ProgressView(value: running.fraction).controlSize(.small)
            }
            .padding(.horizontal, 12).padding(.bottom, 8)
        }
        if let problem = center.problem {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                // Без fixedSize: при нулевой ширине колонки многострочный текст раздул бы минимальную высоту окна.
                Text(problem).font(.caption).textSelection(.enabled).lineLimit(6).help(problem)
                Spacer(minLength: 4)
                Button { center.problem = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).accessibilityLabel("Скрыть сообщение")
            }
            .padding(.horizontal, 12).padding(.bottom, 8)
        }
    }
}
