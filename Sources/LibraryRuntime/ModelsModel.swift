import LibraryKit
import SwiftUI

/// Какой комплект ставить: `revision == nil` — проверенная версия из программы.
struct ModelTarget: Equatable { var ref: ModelRef; var revision: String? }

/// Что лежит на диске и что можно скачать. Читается в фоне; сеть отсюда не используется.
@MainActor
final class ModelsCenter: ObservableObject {
    @Published private(set) var state: ModelsState?
    @Published var isPresented = false
    @Published var selectError: String?

    let root: URL
    private var generation = 0

    init(root: URL = ModelStore.dataRoot) { self.root = root }

    func show() {
        isPresented = true
        refresh()
    }

    func refresh() {
        generation += 1
        let g = generation, root = root
        Task.detached(priority: .userInitiated) { [weak self] in
            let state = ModelCatalog.load(root: root)
            await MainActor.run { [weak self] in
                guard let self, self.generation == g else { return }
                self.state = state
            }
        }
    }

    func select(_ ref: ModelRef) {
        guard ref != state?.selectedASR else { return }
        do {
            try ModelCatalog.select(ref, root: root)
            selectError = nil
        } catch {
            selectError = "Не удалось сохранить выбор модели: \(error.localizedDescription)"
        }
        refresh()
    }

    /// Недостающим моделям подставляет версию из каталога: новая модель без неё не ставится.
    func targets(for refs: [ModelRef]) -> [ModelTarget] {
        refs.map { ref in
            let found = state?.available.filter { $0.ref == ref } ?? []
            let revision = found.contains { $0.revision == nil } ? nil : found.first?.revision
            return ModelTarget(ref: ref, revision: revision)
        }
    }
}

enum SizeText {
    /// «614 МБ», «1,2 ГБ» — в тех же единицах, что и оценки `ModelRef.sizeText`.
    static func bytes(_ count: Int64) -> String {
        let mb = Double(max(0, count)) / 1_048_576
        if mb < 1024 { return "\(Int(mb.rounded())) МБ" }
        return String(format: "%.1f", mb / 1024).replacingOccurrences(of: ".", with: ",") + " ГБ"
    }
}
