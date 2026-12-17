import AppKit
import LibraryKit
import SwiftUI

/// Общие кирпичики окна библиотеки.

/// Плавающая стеклянная панель; с «Уменьшением прозрачности» — сплошная.
struct GlassPanel: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var radius: CGFloat = 20

    @ViewBuilder func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if reduceTransparency {
            content.background(shape.fill(Color(nsColor: .windowBackgroundColor)))
                .overlay(shape.strokeBorder(Color(nsColor: .separatorColor)))
        } else if #available(macOS 26, *) {
            // Подложка под стеклом: под панелью листается текст, без неё он мешает читать.
            content.background(shape.fill(Color(nsColor: .windowBackgroundColor).opacity(0.8)))
                .glassEffect(.regular, in: shape)
        } else {
            content.background(.regularMaterial, in: shape).overlay(shape.strokeBorder(.quaternary))
        }
    }
}

/// Главная кнопка: стеклянная на macOS 26, обычная выделенная раньше.
struct ProminentButton: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(macOS 26, *) { content.buttonStyle(.glassProminent) }
        else { content.buttonStyle(.borderedProminent) }
    }
}

/// Карточка на фоне окна.
struct CardStyle: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        content.padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(Color.primary.opacity(0.05)))
    }
}

extension View {
    func glassPanel(radius: CGFloat = 20) -> some View { modifier(GlassPanel(radius: radius)) }
    func prominent() -> some View { modifier(ProminentButton()) }
    func cardStyle() -> some View { modifier(CardStyle()) }
}

/// Состояние со значком одного цвета с текстом: `Label` в боковой панели красит значок акцентным.
struct StatusMark: View {
    let text: String
    let symbol: String
    let color: Color

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).accessibilityHidden(true)
            Text(text).lineLimit(1)
        }
        .font(.caption.weight(.medium)).foregroundStyle(color)
    }
}

/// Кружок с инициалами.
struct Avatar: View {
    let name: String
    let color: Color
    var size: CGFloat = 32

    var body: some View {
        Text(Self.initials(name))
            .font(.system(size: size * 0.38, weight: .semibold, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Circle().fill(color.gradient))
            .accessibilityHidden(true)
    }

    static func initials(_ name: String) -> String {
        name.split(separator: " ").prefix(2).compactMap { $0.first.map(String.init) }.joined().uppercased()
    }

    /// Вне расшифровки цвет нейтральный: цвета говорящих там свои в каждой встрече.
    static let neutral = Color.gray
}

/// Группы списка встреч: «Сегодня», «Вчера», дальше по месяцам.
enum DayGroup {
    struct Group: Identifiable { var id: String; var meetings: [MeetingSummary] }

    private static let month: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "LLLL"
        return f
    }()
    private static let time: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "HH:mm"
        return f
    }()
    private static let day: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "d MMM, HH:mm"
        return f
    }()

    static func title(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let today = calendar.startOfDay(for: now)
        if calendar.isDate(date, inSameDayAs: today) { return "Сегодня" }
        if let y = calendar.date(byAdding: .day, value: -1, to: today), calendar.isDate(date, inSameDayAs: y) { return "Вчера" }
        let name = month.string(from: date).capitalized
        let year = calendar.component(.year, from: date)
        return year == calendar.component(.year, from: now) ? name : "\(name) \(year)"
    }

    /// Список уже отсортирован: новые сверху, поэтому группы идут подряд.
    static func split(_ meetings: [MeetingSummary]) -> [Group] {
        var out: [Group] = []
        for m in meetings {
            let t = title(m.startedAt)
            if out.last?.id == t { out[out.count - 1].meetings.append(m) } else { out.append(Group(id: t, meetings: [m])) }
        }
        return out
    }

    /// В «Сегодня» и «Вчера» день уже сказан заголовком.
    static func rowDate(_ date: Date) -> String {
        let t = title(date)
        return (t == "Сегодня" || t == "Вчера" ? time : day).string(from: date)
    }
}

struct EmptyHint: View {
    let symbol: String, title: String, text: String
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 34)).foregroundStyle(.tertiary)
            Text(title).font(.headline)
            Text(text).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }
}
