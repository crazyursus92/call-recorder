import LibraryKit
import SwiftUI

/// Лист «Модели»: карточка на модель, состояние, одна главная кнопка, остальное в «…».
struct ModelsView: View {
    @ObservedObject var models: ModelsCenter
    @ObservedObject var jobs: JobController
    @State private var removing: InstalledModel?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Модели").font(.title2.weight(.bold))
                    Text("Для расшифровки и разделения собеседников. Всё работает на этом Mac.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Готово") { models.isPresented = false }.prominent().keyboardShortcut(.cancelAction)
            }
            .padding(20)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    status
                    if let state = models.state {
                        if let error = models.selectError {
                            Label(error, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.orange)
                        }
                        heading("Установлены")
                        if state.installed.isEmpty { hint("Пока ничего не установлено.") }
                        ForEach(state.installed, id: \.rowID) { installed($0, state) }
                        heading("Можно скачать")
                        let offers = offers(state)
                        if offers.isEmpty { hint("Всё известное уже установлено.") }
                        ForEach(offers, id: \.rowID) { offer($0, state) }
                        if state.unsupportedCount > 0 {
                            hint("Есть ещё моделей: \(state.unsupportedCount). Для них нужна новая версия программы.")
                        }
                    } else {
                        ProgressView("Читаю модели…").frame(maxWidth: .infinity)
                    }
                }
                .padding(.horizontal, 20).padding(.bottom, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            footer
        }
        .frame(width: 640, height: 600)
        .confirmationDialog("Удалить модель?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            presenting: removing) { model in
            Button("Удалить", role: .destructive) { jobs.remove(model.ref, revision: model.revision) }
            Button("Отмена", role: .cancel) {}
        } message: { model in
            Text("«\(model.ref.title)», версия \(ModelCatalog.shortRevision(model.revision)), \(SizeText.bytes(model.sizeBytes)). "
                 + "Чтобы вернуть её, придётся скачать заново.")
        }
    }

    /// Каталог помнит прошлую проверку: уже установленную после неё версию не предлагаем.
    private func offers(_ state: ModelsState) -> [AvailableModel] {
        state.available.filter { offer in !state.installed.contains { $0.ref == offer.ref && $0.revision == offer.revision } }
    }

    // MARK: Ход работы и ошибки

    @ViewBuilder private var status: some View {
        if let job = jobs.job {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(job.title + (job.fraction.map { ", \(Int($0 * 100)) %" } ?? "…"))
                    Spacer()
                    if job.kind == .processing {
                        Text("Отменить можно в карточке записи").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Button("Отменить") { jobs.cancelModels() }
                    }
                }
                if let f = job.fraction { ProgressView(value: f) } else { ProgressView().progressViewStyle(.linear) }
                Text("Пока идёт эта работа, другие действия с моделями недоступны.").font(.caption).foregroundStyle(.secondary)
            }
            .cardStyle()
        } else if let problem = jobs.modelProblem {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: problem.isError ? "exclamationmark.triangle.fill" : "xmark.circle").foregroundStyle(.orange)
                Text(problem.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button("Повторить") { jobs.retryModels() }.disabled(jobs.isBusy)
                Button { jobs.dismissModelProblem() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).accessibilityLabel("Скрыть сообщение")
            }
            .cardStyle()
        }
    }

    // MARK: Карточки

    private func installed(_ model: InstalledModel, _ state: ModelsState) -> some View {
        let isASR = model.ref.engine == "whisperkit"
        let selected = model.ref == state.selectedASR
        let needed = model.isActive && (selected || model.ref.id == "community-1")   // нужную сейчас модель удалить нельзя
        return card(symbol: isASR ? "waveform" : "person.2.wave.2", title: model.ref.title,
                    state: needed ? ("Используется", "checkmark.circle.fill", Color.accentColor) : ("Установлена", "internaldrive", .secondary),
                    details: [SizeText.bytes(model.sizeBytes), model.installedAt.map { "установлена \(DateText.short($0))" }],
                    revision: model.revision) {
            if isASR, !selected, model.isActive {
                Button("Использовать") { models.select(model.ref) }.prominent()
                    .help("Для новых расшифровок и «Весь процесс заново»")
            }
            Menu {
                Button("Удалить…", role: .destructive) { removing = model }.disabled(jobs.isBusy || needed)
                if needed { Text(isASR ? "Выберите другую модель, чтобы удалить эту" : "Нужна для расшифровки") }
            } label: { Image(systemName: "ellipsis.circle").accessibilityLabel("Действия с моделью «\(model.ref.title)»") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        }
    }

    private func offer(_ model: AvailableModel, _ state: ModelsState) -> some View {
        let isASR = model.ref.engine == "whisperkit"
        let label: (String, String, Color)
        switch model.kind {
        case .update: label = ("Есть обновление", "arrow.triangle.2.circlepath", Color.accentColor)
        case .new: label = ("Новая, не проверена автором программы", "exclamationmark.triangle", .orange)
        case .builtin: label = (model.ref == state.selectedASR ? "Выбрана, но не скачана" : "Не скачана", "icloud.and.arrow.down", .secondary)
        }
        return card(symbol: isASR ? "waveform" : "person.2.wave.2", title: model.ref.title, state: label,
                    details: [model.sizeBytes.map(SizeText.bytes) ?? model.ref.sizeText], revision: model.revision) {
            Button(model.kind == .update ? "Обновить" : model.kind == .new ? "Установить" : "Скачать") {
                jobs.install([ModelTarget(ref: model.ref, revision: model.revision)])
            }
            .disabled(jobs.isBusy)
            // Выбрать можно и ещё не скачанную: тогда её предложит баннер.
            if isASR, model.ref != state.selectedASR, !state.installed.contains(where: { $0.ref == model.ref }) {
                Menu {
                    Button("Использовать для расшифровки") { models.select(model.ref) }
                } label: { Image(systemName: "ellipsis.circle").accessibilityLabel("Действия с моделью «\(model.ref.title)»") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }
        }
    }

    private func card<Actions: View>(symbol: String, title: String, state: (String, String, Color), details: [String?], revision: String?,
                                     @ViewBuilder actions: () -> Actions) -> some View {
        // Хеш версии нужен редко: он в подсказке, не в строке.
        let help = revision.map { "\(title), версия \(ModelCatalog.shortRevision($0))" } ?? title
        return HStack(spacing: 12) {
            Image(systemName: symbol).font(.title2).foregroundStyle(.secondary).frame(width: 32).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.body.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                StatusMark(text: state.0, symbol: state.1, color: state.2)
                Text(details.compactMap { $0 }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            actions()
        }
        .cardStyle()
        .help(help)
        .accessibilityElement(children: .contain)
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.headline).padding(.top, 8).accessibilityAddTraits(.isHeader)
    }

    private func hint(_ text: String) -> some View { Text(text).font(.callout).foregroundStyle(.secondary) }

    private var footer: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(models.state?.checkedAt.map { "Проверка обновлений: \(DateText.short($0))" } ?? "Обновления ещё не проверялись.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Сеть используется только по нажатию. Загрузка идёт, пока открыто окно библиотеки (этот лист можно закрыть).")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button("Проверить обновления") { jobs.checkModels() }.disabled(jobs.isBusy)
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
    }
}

private extension InstalledModel { var rowID: String { "\(ref.id)/\(revision)" } }
private extension AvailableModel { var rowID: String { "\(ref.id)/\(revision ?? "")/\(kind)" } }
