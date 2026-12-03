import AppKit

/// Space のアイコンを選ぶ吹き出し（Arc の「Change Space Icon…」と同じ）。上で「絵文字」と「アイコン」を切り替え、
/// 8 列の格子から選ぶ。選んだらすぐ付けて閉じる。付いているときは下に「アイコンを外す」を出す
@MainActor
final class SpaceIconPicker: NSViewController {
    private let current: SpaceIcon?
    private let onPick: (SpaceIcon?) -> Void
    var onDone: (() -> Void)?
    private var showsEmoji: Bool
    private let tabs = PillTabs([String(localized: "絵文字"), String(localized: "アイコン")])
    private let grid = NSView()
    private static let columns = 8
    private static let cell: CGFloat = 34

    init(current: SpaceIcon?, onPick: @escaping (SpaceIcon?) -> Void) {
        self.current = current
        self.onPick = onPick
        if case .emoji? = current { showsEmoji = true } else { showsEmoji = false }
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView()
        tabs.selected = showsEmoji ? 0 : 1
        tabs.onChange = { [weak self] index in
            self?.showsEmoji = index == 0
            self?.fill()
        }
        tabs.translatesAutoresizingMaskIntoConstraints = false
        grid.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(tabs)
        root.addSubview(grid)
        let width = Self.cell * CGFloat(Self.columns)
        var constraints = [
            tabs.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            tabs.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            grid.topAnchor.constraint(equalTo: tabs.bottomAnchor, constant: 12),
            grid.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            grid.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            grid.widthAnchor.constraint(equalToConstant: width),
            grid.heightAnchor.constraint(equalToConstant: Self.cell * 8),
        ]
        if current != nil {
            let remove = NSButton(title: String(localized: "アイコンを外す"), target: self, action: #selector(removeIcon))
            remove.isBordered = false
            remove.font = .systemFont(ofSize: 12, weight: .medium)
            remove.contentTintColor = .secondaryLabelColor
            remove.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(remove)
            constraints += [
                remove.topAnchor.constraint(equalTo: grid.bottomAnchor, constant: 8),
                remove.centerXAnchor.constraint(equalTo: root.centerXAnchor),
                remove.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
            ]
        } else {
            constraints.append(grid.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14))
        }
        NSLayoutConstraint.activate(constraints)
        view = root
        fill()
    }

    private func fill() {
        grid.subviews.forEach { $0.removeFromSuperview() }
        let items: [SpaceIcon] = showsEmoji ? SpaceIcon.emojis.map { .emoji($0) } : SpaceIcon.symbols.map { .symbol($0) }
        for (i, item) in items.prefix(Self.columns * 8).enumerated() {
            let cell = IconCell(icon: item, selected: item == current)
            let row = i / Self.columns, column = i % Self.columns
            cell.frame = NSRect(x: CGFloat(column) * Self.cell, y: Self.cell * CGFloat(7 - row), width: Self.cell, height: Self.cell)
            cell.onPick = { [weak self] in self?.pick(item) }
            grid.addSubview(cell)
        }
    }

    private func pick(_ icon: SpaceIcon?) {
        onPick(icon)
        onDone?()
    }

    @objc private func removeIcon() { pick(nil) }
}

/// 格子の 1 マス。ホバーで淡い角丸の面を敷く
@MainActor
private final class IconCell: HoverView {
    let icon: SpaceIcon
    let selected: Bool
    var onPick: (() -> Void)?

    init(icon: SpaceIcon, selected: Bool) {
        self.icon = icon
        self.selected = selected
        super.init(frame: .zero)
        setAccessibilityRole(.button)
        switch icon {
        case .emoji(let value): setAccessibilityLabel(value)
        case .symbol(let name): setAccessibilityLabel(name)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        if isHovered || selected {
            NSColor.labelColor.withAlphaComponent(selected ? 0.16 : 0.09).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 7, yRadius: 7).fill()
        }
        icon.draw(in: bounds, size: 17, color: .labelColor)
    }

    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onPick?() }
    }

    override func accessibilityPerformPress() -> Bool { onPick?(); return true }
}

/// 2 つの切り替え（丸い溝の中で、選んだ方を青く塗る。Arc の Emoji／Icon と同じ）
@MainActor
final class PillTabs: NSView {
    var onChange: ((Int) -> Void)?
    var selected = 0 { didSet { needsDisplay = true } }
    private let titles: [String]

    init(_ titles: [String]) {
        self.titles = titles
        super.init(frame: .zero)
        setAccessibilityRole(.tabGroup)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private static let font = NSFont.systemFont(ofSize: 13, weight: .medium)

    private var segmentWidth: CGFloat {
        titles.map { ceil(($0 as NSString).size(withAttributes: [.font: Self.font]).width) + 28 }.max() ?? 60
    }

    override var intrinsicContentSize: NSSize { NSSize(width: segmentWidth * CGFloat(titles.count) + 4, height: 28) }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(0.08).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        let width = segmentWidth
        for (i, title) in titles.enumerated() {
            let rect = NSRect(x: 2 + CGFloat(i) * width, y: 2, width: width, height: bounds.height - 4)
            if i == selected {
                NSColor.controlAccentColor.setFill()
                NSBezierPath(roundedRect: rect, xRadius: 6.5, yRadius: 6.5).fill()
            }
            let text = NSAttributedString(string: title, attributes: [
                .font: Self.font, .foregroundColor: i == selected ? NSColor.white : NSColor.labelColor.withAlphaComponent(0.8),
            ])
            let size = text.size()
            text.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
        }
    }

    override func mouseDown(with event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x - 2
        let index = min(titles.count - 1, max(0, Int(x / segmentWidth)))
        guard index != selected else { return }
        selected = index
        onChange?(index)
    }
}
