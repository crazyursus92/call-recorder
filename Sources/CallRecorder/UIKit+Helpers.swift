import AppKit

/// Небольшие помощники для сборки окон на AppKit.
enum UI {
    static func label(_ s: String, size: CGFloat = 13, color: NSColor = .labelColor, wrap: Bool = false,
                      width: CGFloat? = nil) -> NSTextField {
        let f = NSTextField(labelWithString: s)
        f.font = .systemFont(ofSize: size)
        f.textColor = color
        if wrap {
            f.lineBreakMode = .byWordWrapping
            f.maximumNumberOfLines = 0
            if let width { f.preferredMaxLayoutWidth = width }
        }
        return f
    }

    static func hint(_ s: String, width: CGFloat) -> NSTextField {
        label(s, size: 11, color: .secondaryLabelColor, wrap: true, width: width)
    }

    static func field(_ value: String, placeholder: String = "", secure: Bool = false) -> NSTextField {
        let f: NSTextField = secure ? NSSecureTextField() : NSTextField()
        f.stringValue = value
        f.placeholderString = placeholder
        (f.cell as? NSTextFieldCell)?.sendsActionOnEndEditing = true
        f.translatesAutoresizingMaskIntoConstraints = false
        f.widthAnchor.constraint(greaterThanOrEqualToConstant: 280).isActive = true
        return f
    }

    static func button(_ title: String, _ target: AnyObject, _ action: Selector) -> NSButton {
        let b = NSButton(title: title, target: target, action: action)
        b.bezelStyle = .rounded
        return b
    }

    /// Флажок вместо NSSwitch: NSSwitch тянет Core Animation/Metal и заметно раздувает память процесса.
    static func toggle(_ on: Bool, _ target: AnyObject, _ action: Selector) -> NSButton {
        let s = NSButton(checkboxWithTitle: "", target: target, action: action)
        s.state = on ? .on : .off
        return s
    }

    static func vstack(_ views: [NSView], spacing: CGFloat = 10) -> NSStackView {
        let s = NSStackView(views: views)
        s.orientation = .vertical
        s.alignment = .leading
        s.spacing = spacing
        return s
    }

    static func hstack(_ views: [NSView], spacing: CGFloat = 8) -> NSStackView {
        let s = NSStackView(views: views)
        s.orientation = .horizontal
        s.alignment = .centerY
        s.spacing = spacing
        return s
    }

    /// Контейнер с отступами для вкладки.
    static func padded(_ content: NSView, inset: CGFloat = 20) -> NSView {
        let v = NSView()
        content.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: v.topAnchor, constant: inset),
            content.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: inset),
            content.trailingAnchor.constraint(lessThanOrEqualTo: v.trailingAnchor, constant: -inset),
            content.bottomAnchor.constraint(lessThanOrEqualTo: v.bottomAnchor, constant: -inset),
        ])
        return v
    }

    static func grid(_ rows: [[NSView]]) -> NSGridView {
        let g = NSGridView(views: rows)
        g.rowSpacing = 10
        g.columnSpacing = 12
        g.column(at: 0).xPlacement = .trailing
        g.rowAlignment = .firstBaseline
        return g
    }

    /// Документ начинается сверху; высота определяется содержимым без обрезания вкладки.
    static func scrollable(_ content: NSView, inset: CGFloat = 20) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let document = TopAlignedDocument()
        document.translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(content)
        scroll.documentView = document
        NSLayoutConstraint.activate([
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            content.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: inset),
            content.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -inset),
            content.topAnchor.constraint(equalTo: document.topAnchor, constant: inset),
            content.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -inset),
        ])
        return scroll
    }
}

private final class TopAlignedDocument: NSView {
    override var isFlipped: Bool { true }
}
