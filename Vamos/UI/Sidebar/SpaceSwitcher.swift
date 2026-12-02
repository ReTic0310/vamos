import AppKit

/// サイドバーの最下部の Space の切り替え欄（9.2）。Space ごとに小さな丸を並べ、今の Space を大きく濃く出す。
/// 項目をドラッグして丸に落とすと、その Space へ移る
@MainActor
final class SpaceSwitcher: NSView {
    private let browser: Browser
    private let stack = NSStackView()
    private let addButton = NSButton()
    var onAdd: (() -> Void)?
    var menuProvider: ((UUID) -> NSMenu?)?

    init(browser: Browser) {
        self.browser = browser
        super.init(frame: .zero)
        stack.orientation = .horizontal
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        addButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "新しい Space")
        addButton.isBordered = false
        addButton.contentTintColor = .secondaryLabelColor
        addButton.toolTip = "新しい Space"
        addButton.target = self
        addButton.action = #selector(add)
        addButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        addSubview(addButton)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 36),
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: addButton.leadingAnchor, constant: -4),
            addButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            addButton.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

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
            dot.color = NSColor(hex: space.color) ?? .gray
            dot.isActive = space.id == browser.state.activeSpaceID
            dot.toolTip = space.name
            dot.needsDisplay = true
        }
    }

    @objc private func add() { onAdd?() }

    fileprivate func clicked(_ dot: Dot) {
        guard let id = dot.id else { return }
        browser.switchSpace(id)
    }

    fileprivate func dropped(_ item: UUID, on dot: Dot) {
        guard let id = dot.id else { return }
        browser.move(item, to: .space(id))
    }

    fileprivate func menu(for dot: Dot) -> NSMenu? { dot.id.flatMap { menuProvider?($0) } }

    @MainActor
    fileprivate final class Dot: HoverView {
        weak var switcher: SpaceSwitcher?
        var id: UUID?
        var color: NSColor = .gray
        var isActive = false
        private var isDropTarget = false { didSet { needsDisplay = true } }

        override init(frame: NSRect) {
            super.init(frame: frame)
            registerForDraggedTypes([.vamosItem])
            NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: 22), heightAnchor.constraint(equalToConstant: 26)])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func draw(_ dirtyRect: NSRect) {
            if isHovered || isDropTarget {
                Theme.fill(.hover, effectiveAppearance).setFill()
                NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
            }
            let side: CGFloat = isActive ? 9 : 7
            let rect = NSRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
            (isActive ? color : color.withAlphaComponent(0.55)).setFill()
            NSBezierPath(ovalIn: rect).fill()
            if isActive {
                NSColor.labelColor.withAlphaComponent(0.5).setStroke()
                let ring = NSBezierPath(ovalIn: rect.insetBy(dx: -2.5, dy: -2.5))
                ring.lineWidth = 1
                ring.stroke()
            }
        }

        override func mouseUp(with event: NSEvent) { switcher?.clicked(self) }
        override func menu(for event: NSEvent) -> NSMenu? { switcher?.menu(for: self) }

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
