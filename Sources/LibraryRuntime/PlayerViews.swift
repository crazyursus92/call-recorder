import LibraryKit
import SwiftUI

/// Одна плавающая панель: управление, шкала и лента говорящих.
struct PlayerPanel: View {
    @ObservedObject var model: MeetingModel
    @ObservedObject var playback: PlaybackState
    @State private var dragging = false
    @State private var scrub = 0.0
    @State private var showVolume = false

    private var presentation: TranscriptPresentation? {
        if case .loaded(let p) = model.content, !p.lines.isEmpty { return p }
        return nil
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                Button { model.skip(-10) } label: { Image(systemName: "gobackward.10") }
                    .accessibilityLabel("Назад на 10 секунд")
                Button { model.togglePlay() } label: {
                    Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill").font(.title).frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(playback.isPlaying ? "Пауза" : "Воспроизвести")
                .help("Пробел — пуск и пауза, ← → — перемотка на 5 секунд")
                Button { model.skip(10) } label: { Image(systemName: "goforward.10") }
                    .accessibilityLabel("Вперёд на 10 секунд")

                Text(Formatting.clock(dragging ? scrub : playback.time)).font(.callout.monospacedDigit())
                Slider(value: Binding(get: { dragging ? scrub : playback.time }, set: { scrub = $0 }),
                       in: 0...max(playback.duration, 1)) { editing in
                    dragging = editing
                    if !editing { model.seek(to: scrub) }
                }
                .accessibilityLabel("Положение в записи")
                .accessibilityValue("\(Formatting.clock(playback.time)) из \(Formatting.clock(playback.duration))")
                Text(Formatting.clock(playback.duration)).font(.callout.monospacedDigit()).foregroundStyle(.secondary)

                Menu {
                    Picker("Скорость", selection: $model.rate) {
                        ForEach(DualPlayer.rates, id: \.self) { Text(label($0)).tag($0) }
                    }
                    .pickerStyle(.inline).labelsHidden()
                } label: { Text(label(model.rate)).font(.callout.monospacedDigit()) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Скорость воспроизведения").accessibilityValue(label(model.rate))
                Button { showVolume.toggle() } label: { Image(systemName: "speaker.wave.2.fill") }
                    .accessibilityLabel("Громкость дорожек").help("Громкость: вы и собеседники")
                    .popover(isPresented: $showVolume, arrowEdge: .top) { volumes }
            }
            .buttonStyle(.borderless).imageScale(.large)

            if let p = presentation {
                SpeakerRibbon(presentation: p, model: model, playback: playback)
                Legend(items: p.legend)
            }
        }
        .disabled(!model.summary.hasAudio)
        .padding(.horizontal, 20).padding(.vertical, 12)
        .glassPanel()
        .frame(maxWidth: 800)
        .padding(.horizontal, 16).padding(.bottom, 16).padding(.top, 8)
    }

    private var volumes: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
            volume("mic.fill", "Вы", $model.micVolume)
            volume("person.wave.2.fill", "Собеседники", $model.systemVolume)
        }
        .padding(16)
        // Esc закрывает поповер, даже если фокус на ползунке.
        .background(Button("Закрыть") { showVolume = false }.keyboardShortcut(.cancelAction).opacity(0).accessibilityHidden(true))
    }

    private func volume(_ symbol: String, _ title: String, _ value: Binding<Float>) -> some View {
        GridRow {
            Label(title, systemImage: symbol)
            Slider(value: Binding(get: { Double(value.wrappedValue) }, set: { value.wrappedValue = Float($0) }), in: 0...1)
                .frame(width: 160)
                .accessibilityLabel("Громкость: \(title)")
        }
    }

    private func label(_ r: Float) -> String { (r == r.rounded() ? "\(Int(r))" : String(format: "%g", r).replacingOccurrences(of: ".", with: ",")) + "×" }
}

struct SpeakerRibbon: View {
    let presentation: TranscriptPresentation
    @ObservedObject var model: MeetingModel
    @ObservedObject var playback: PlaybackState

    private var total: Double { max(playback.duration, presentation.duration, 1) }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                RibbonBlocks(blocks: presentation.ribbon, total: total).equatable()
                Capsule().fill(Color.primary).frame(width: 2)
                    .offset(x: max(0, min(geo.size.width - 2, geo.size.width * playback.time / total)))
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                model.seek(to: max(0, min(total, v.location.x / max(geo.size.width, 1) * total)))
            })
        }
        .frame(height: 20)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Лента говорящих")
        .accessibilityHint("Нажмите, чтобы перемотать к выбранному моменту")
    }
}

struct RibbonBlocks: View, Equatable {
    let blocks: [RibbonBlock]
    let total: Double

    var body: some View {
        Canvas { ctx, size in
            let rowH = (size.height - 4) / 2
            ctx.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 5), with: .color(.secondary.opacity(0.10)))
            for b in blocks {
                let y = b.track == "mic" ? 0 : rowH + 4
                let x = size.width * b.start / total
                let w = max(1.5, size.width * (b.end - b.start) / total)
                ctx.fill(Path(roundedRect: CGRect(x: x, y: y, width: w, height: rowH), cornerRadius: 2),
                         with: .color(Palette.color(b.colorIndex).opacity(0.85)))
            }
        }
        .drawingGroup()
    }
}

struct Legend: View {
    let items: [SpeakerLegend]
    @Environment(\.whoIs) private var whoIs
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(items) { s in
                    HStack(spacing: 4) {
                        Circle().fill(Palette.color(s.colorIndex)).frame(width: 8, height: 8)
                        Text(s.name).italic(s.isGuess)
                        if s.isGuess { Image(systemName: "questionmark.circle").imageScale(.small) }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                    .onTapGesture { if s.isAssignable { whoIs?.open(s.id) } }
                    .help(s.isAssignable ? "Кто это? Нажмите, чтобы назвать говорящего.\n" + (s.hint ?? "") : (s.hint ?? ""))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(s.isGuess ? "\(s.name), предположение" : s.name)
                    .accessibilityAddTraits(s.isAssignable ? .isButton : [])
                    .accessibilityAction { if s.isAssignable { whoIs?.open(s.id) } }
                    .accessibilityHint(s.isAssignable ? "Назвать говорящего" : "")
                }
            }
        }
    }
}
