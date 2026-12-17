import LibraryKit
import SwiftUI

/// Полоса «нужны модели» в окне: карточка с состоянием, одна главная кнопка.
struct ModelsBanner: View {
    @ObservedObject var models: ModelsCenter
    @ObservedObject var jobs: JobController

    private var missing: [ModelRef] { models.state?.missing ?? [] }

    var body: some View {
        if let job = jobs.job, case .installing = job.kind {
            bar("arrow.down.circle", .accentColor) {
                Text(job.title + (job.fraction.map { ", \(Int($0 * 100)) %" } ?? "…"))
                if let f = job.fraction { ProgressView(value: f) } else { ProgressView().progressViewStyle(.linear) }
                Text("Не закрывайте окно библиотеки, пока идёт загрузка.").font(.caption).foregroundStyle(.secondary)
            } actions: {
                Button("Отменить") { jobs.cancelModels() }
                more
            }
        } else if let problem = jobs.modelProblem, case .install = problem.action {
            bar(problem.isError ? "exclamationmark.triangle.fill" : "xmark.circle", .orange) {
                Text(problem.text).lineLimit(3).help(problem.text).textSelection(.enabled)
            } actions: {
                Button("Повторить") { jobs.retryModels() }.prominent().disabled(jobs.isBusy)
                more
                Button { jobs.dismissModelProblem() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).accessibilityLabel("Скрыть сообщение")
            }
        } else if !missing.isEmpty {
            bar("arrow.down.circle", .orange) {
                Text("Для расшифровки нужно скачать: \(missing.map(\.title).joined(separator: ", "))")
                    .lineLimit(2)
                Text("Всего \(models.state?.missingSizeText ?? ""). Записи, которые ждут модель, обработаются сами."
                     + (jobs.isBusy ? " Скачать можно после окончания текущей работы." : ""))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            } actions: {
                Button("Скачать") { jobs.install(models.targets(for: missing)) }.prominent().disabled(jobs.isBusy)
                more
            }
        }
    }

    private var more: some View { Button("Подробнее") { models.show() } }

    private func bar<Content: View, Actions: View>(_ symbol: String, _ color: Color,
                                                   @ViewBuilder content: () -> Content,
                                                   @ViewBuilder actions: () -> Actions) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.title2).foregroundStyle(color).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4, content: content)
            Spacer(minLength: 8)
            actions()
        }
        .cardStyle()
        .padding(.horizontal, 16).padding(.top, 12)
        .accessibilityElement(children: .contain)
    }
}
