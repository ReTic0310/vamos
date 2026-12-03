import AppKit

/// サイドバーの最下部の Space の切り替え欄（9.2）。Arc と同じく、Space ごとの小さな印を真ん中に並べ、今の Space だけを濃く出す。
/// 右端の「＋」で Space を作る。項目をドラッグして印に落とすと、その Space へ移る
@MainActor
final class SpaceSwitcher: NSView {
    private let browser: Browser
    private let stack = NSStackView()
    private let addButton = IconButton("plus", "新しい Space", size: 30)
    /// 左端：ダウンロードがあったときだけ出す
    let downloadsButton = DownloadsButton()
    var onAdd: (() -> Void)?
    /// 右クリックで、その Space の編集の画面を出す（メニューを挟まない）
    var onEdit: ((UUID) -> Void)?

    init(browser: Browser) {
        self.browser = browser
        super.init(frame: .zero)
        stack.orientation = .horizontal
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        addButton.restingAlpha = 0.85
        addButton.onClick = { [weak self] in self?.onAdd?() }
        addSubview(stack)
        addSubview(addButton)
        addSubview(downloadsButton)
        downloadsButton.isHidden = true
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 46),
            stack.centerXAnchor.constraint(equalTo: centerXAnchor).withPriority(.defaultHigh),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -2),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 34),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: addButton.leadingAnchor, constant: -4),
            addButton.trailingAnchor.constraint(equalTo: trailingAnchor),
            addButton.centerYAnchor.constraint(equalTo: stack.centerYAnchor),
            downloadsButton.leadingAnchor.constraint(equalTo: leadingAnchor),
            downloadsButton.centerYAnchor.constraint(equalTo: stack.centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { true }

    func render() {
        let spaces = browser.state.spaces
        var dots = stack.arrangedSubviews.compactMap { $0 as? Dot }
        while dots.count > spaces.count { dots.removeLast().removeFromSuperview() }
        while dots.count < spaces.count {
            let dot = Dot()
            dot.switcher = self
            stack.addArrangedSubview(dot)
            dots.append(dot)
        }
        for (dot, space) in zip(dots, spaces) {
            dot.id = space.id
            dot.isActive = space.id == browser.state.activeSpaceID
            dot.toolTip = space.name
            dot.setAccessibilityLabel("Space「\(space.name)」")
            dot.needsDisplay = true
        }
        addButton.needsDisplay = true
        downloadsButton.render()
    }

    /// ポップオーバーを出す位置：新しい Space は「＋」、既存の Space はその印
    func anchor(for id: UUID?) -> NSView {
        guard let id else { return addButton }
        return stack.arrangedSubviews.compactMap { $0 as? Dot }.first { $0.id == id } ?? self
    }

    fileprivate func clicked(_ dot: Dot) {
        guard let id = dot.id else { return }
        browser.switchSpace(id)
    }

    fileprivate func dropped(_ item: UUID, on dot: Dot) {
        guard let id = dot.id else { return }
        browser.move(item, to: .space(id))
    }

    fileprivate func edit(_ dot: Dot) { if let id = dot.id { onEdit?(id) } }

    @MainActor
    fileprivate final class Dot: HoverView {
        weak var switcher: SpaceSwitcher?
        var id: UUID?
        var isActive = false
        private var isDropTarget = false { didSet { needsDisplay = true } }

        override init(frame: NSRect) {
            super.init(frame: frame)
            registerForDraggedTypes([.vamosItem])
            setAccessibilityRole(.button)
            translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: 26), heightAnchor.constraint(equalToConstant: 30)])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override var mouseDownCanMoveWindow: Bool { false }
        override func accessibilityPerformPress() -> Bool { switcher?.clicked(self); return true }

        override func draw(_ dirtyRect: NSRect) {
            let colors = Theme.colors
            if isHovered || isDropTarget {
                (isDropTarget ? colors.press : colors.hover).setFill()
                NSBezierPath(roundedRect: bounds, xRadius: Theme.buttonRadius, yRadius: Theme.buttonRadius).fill()
            }
            let side: CGFloat = isActive ? 8 : 7
            let rect = NSRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
            colors.fg.withAlphaComponent(isActive ? 0.9 : (isHovered ? 0.6 : 0.3)).setFill()
            NSBezierPath(ovalIn: rect).fill()
        }

        override func mouseUp(with event: NSEvent) {
            if bounds.contains(convert(event.locationInWindow, from: nil)) { switcher?.clicked(self) }
        }

        override func rightMouseDown(with event: NSEvent) { switcher?.edit(self) }
        override func menu(for event: NSEvent) -> NSMenu? { nil }

        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
            guard SidebarDrag.id(from: sender) != nil, !isActive else { return [] }
            isDropTarget = true
            return .move
        }

        override func draggingExited(_ sender: (any NSDraggingInfo)?) { isDropTarget = false }

        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            isDropTarget = false
            guard let item = SidebarDrag.id(from: sender) else { return false }
            switcher?.dropped(item, on: self)
            return true
        }
    }
}
