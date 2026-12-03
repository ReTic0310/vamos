import AppKit

/// ⌃Tab の一覧（9.18）。ウィンドウの中央に出す暗い角丸の板に、最近使ったタブを横に並べる。
/// 項目はページの縮小画像と、その下のアイコンと題名。選んでいる項目は Space の色の角丸で囲む（Arc と同じ【実測 2026-12-03】）
@MainActor
final class TabSwitcherPanel: NSView {
    struct Item {
        var id: UUID
        var title: String
        var icon: NSImage?
        var thumbnail: NSImage?
    }

    static let itemWidth: CGFloat = 176
    static let thumbnailHeight: CGFloat = 110
    static let padding: CGFloat = 12
    static let spacing: CGFloat = 6

    var onHover: ((Int) -> Void)?
    var onClick: ((Int) -> Void)?

    private let material = NSVisualEffectView()
    private let stack = NSStackView()
    private var cells: [Cell] = []
    private(set) var items: [Item] = []
    private(set) var selection = 0
    private var accent: NSColor = .controlAccentColor
    /// 出したときのポインタの位置。ポインタが動くまでは、項目に載っていても選びを変えない（⌃Tab を押した瞬間に、
    /// たまたまポインタの下に出た項目が選ばれないように）
    private let pointerAtShow = NSEvent.mouseLocation
    private var pointerMoved = false

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        appearance = NSAppearance(named: .darkAqua)
        material.material = .hudWindow
        material.blendingMode = .withinWindow
        material.state = .active
        material.wantsLayer = true
        material.layer?.cornerRadius = 16
        material.layer?.cornerCurve = .continuous
        material.layer?.masksToBounds = true
        material.layer?.borderWidth = 1
        material.layer?.borderColor = NSColor.white.withAlphaComponent(0.1).cgColor
        material.translatesAutoresizingMaskIntoConstraints = false
        addSubview(material)
        stack.orientation = .horizontal
        stack.spacing = Self.spacing
        stack.edgeInsets = NSEdgeInsets(top: Self.padding, left: Self.padding, bottom: Self.padding, right: Self.padding)
        stack.translatesAutoresizingMaskIntoConstraints = false
        material.addSubview(stack)
        NSLayoutConstraint.activate([
            material.leadingAnchor.constraint(equalTo: leadingAnchor),
            material.trailingAnchor.constraint(equalTo: trailingAnchor),
            material.topAnchor.constraint(equalTo: topAnchor),
            material.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: material.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: material.trailingAnchor),
            stack.topAnchor.constraint(equalTo: material.topAnchor),
            stack.bottomAnchor.constraint(equalTo: material.bottomAnchor),
        ])
        shadow = {
            let shadow = NSShadow()
            shadow.shadowBlurRadius = 24
            shadow.shadowOffset = NSSize(width: 0, height: -6)
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
            return shadow
        }()
        setAccessibilityRole(.list)
        setAccessibilityLabel(String(localized: "最近使ったタブ"))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// 並びと選びを反映する。並びが同じなら項目は作り直さない
    func update(items: [Item], selection: Int, accent: NSColor) {
        self.accent = accent
        if items.map(\.id) != self.items.map(\.id) || cells.count != items.count {
            cells.forEach { $0.removeFromSuperview() }
            cells = items.indices.map { index in
                let cell = Cell()
                cell.onHover = { [weak self] in
                    guard let self, index != self.selection, self.hasPointerMoved() else { return }
                    self.onHover?(index)
                }
                cell.onClick = { [weak self] in self?.onClick?(index) }
                stack.addArrangedSubview(cell)
                return cell
            }
        }
        self.items = items
        self.selection = selection
        for (index, cell) in cells.enumerated() {
            cell.configure(items[index], selected: index == selection, accent: accent)
        }
    }

    private func hasPointerMoved() -> Bool {
        if !pointerMoved, NSEvent.mouseLocation != pointerAtShow { pointerMoved = true }
        return pointerMoved
    }

    /// 縮小画像が後から撮れた
    func setThumbnail(_ image: NSImage, for id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].thumbnail = image
        cells[index].configure(items[index], selected: index == selection, accent: accent)
    }

    // MARK: - 項目

    private final class Cell: NSView {
        var onHover: (() -> Void)?
        var onClick: (() -> Void)?
        private let highlight = NSView()
        private let thumbnail = NSImageView()
        private let placeholder = NSImageView()
        private let icon = NSImageView()
        private let title = NSTextField(labelWithString: "")
        private var tracking: NSTrackingArea?

        init() {
            super.init(frame: .zero)
            translatesAutoresizingMaskIntoConstraints = false
            highlight.wantsLayer = true
            highlight.layer?.cornerRadius = 10
            highlight.layer?.cornerCurve = .continuous
            thumbnail.wantsLayer = true
            thumbnail.imageScaling = .scaleProportionallyUpOrDown
            thumbnail.imageAlignment = .alignTop
            thumbnail.layer?.cornerRadius = 6
            thumbnail.layer?.cornerCurve = .continuous
            thumbnail.layer?.masksToBounds = true
            thumbnail.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
            placeholder.imageScaling = .scaleProportionallyUpOrDown
            placeholder.alphaValue = 0.6
            icon.imageScaling = .scaleProportionallyUpOrDown
            title.font = .systemFont(ofSize: 12, weight: .medium)
            title.textColor = .white
            title.lineBreakMode = .byTruncatingTail
            title.maximumNumberOfLines = 1
            title.cell?.truncatesLastVisibleLine = true
            for view in [highlight, thumbnail, placeholder, icon, title] as [NSView] {
                view.translatesAutoresizingMaskIntoConstraints = false
                addSubview(view)
            }
            let inset: CGFloat = 6
            NSLayoutConstraint.activate([
                widthAnchor.constraint(equalToConstant: TabSwitcherPanel.itemWidth),
                highlight.leadingAnchor.constraint(equalTo: leadingAnchor),
                highlight.trailingAnchor.constraint(equalTo: trailingAnchor),
                highlight.topAnchor.constraint(equalTo: topAnchor),
                highlight.bottomAnchor.constraint(equalTo: bottomAnchor),
                thumbnail.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
                thumbnail.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
                thumbnail.topAnchor.constraint(equalTo: topAnchor, constant: inset),
                thumbnail.heightAnchor.constraint(equalToConstant: TabSwitcherPanel.thumbnailHeight),
                placeholder.centerXAnchor.constraint(equalTo: thumbnail.centerXAnchor),
                placeholder.centerYAnchor.constraint(equalTo: thumbnail.centerYAnchor),
                placeholder.widthAnchor.constraint(equalToConstant: 32),
                placeholder.heightAnchor.constraint(equalToConstant: 32),
                icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset + 2),
                icon.centerYAnchor.constraint(equalTo: title.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 14),
                icon.heightAnchor.constraint(equalToConstant: 14),
                title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
                title.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -inset),
                title.topAnchor.constraint(equalTo: thumbnail.bottomAnchor, constant: 8),
                title.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            ])
            setAccessibilityElement(true)
            setAccessibilityRole(.button)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        func configure(_ item: Item, selected: Bool, accent: NSColor) {
            thumbnail.image = item.thumbnail
            let fallback = item.icon ?? NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
            placeholder.image = fallback
            placeholder.isHidden = item.thumbnail != nil
            icon.image = fallback
            title.stringValue = item.title
            highlight.layer?.backgroundColor = selected ? accent.withAlphaComponent(0.55).cgColor : NSColor.clear.cgColor
            setAccessibilityLabel(item.title)
            setAccessibilitySelected(selected)
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
            addTrackingArea(area)
            tracking = area
        }

        override func mouseEntered(with event: NSEvent) { onHover?() }
        /// 出たときからポインタの下にあった項目は、ポインタを動かしたところで選ぶ（mouseEntered は出たときに来て、そのときは選ばない）
        override func mouseMoved(with event: NSEvent) { onHover?() }
        override func mouseDown(with event: NSEvent) { onClick?() }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }
}
