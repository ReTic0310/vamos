import AppKit

/// サイドバーの最下部の Space の切り替え欄（9.2）。Arc と同じく、Space ごとの小さな印を真ん中に並べ、今の Space だけを濃く出す。
/// 右端の「＋」で Space を作る。項目をドラッグして印に落とすと、その Space へ移る
@MainActor
final class SpaceSwitcher: NSView {
    private let browser: WindowBrowser
    private let stack = NSStackView()
    /// 印が多くて収まらないときは横にスクロールする（はみ出した側の端は薄くする）
    private let scroll = WheelScrollView()
    private var scrollWidth: NSLayoutConstraint!
    private let fade = CAGradientLayer()
    private static let dotWidth: CGFloat = 20
    /// アイコンのある Space があるときの間隔（アイコンは印より大きいので広げる）
    private static let iconWidth: CGFloat = 26
    private let addButton = IconButton("plus", String(localized: "新しい Space"), size: 30)
    /// 左端：ライブラリ（アーカイブ・履歴・ダウンロード。Arc と同じ位置）
    private let libraryButton = IconButton("archivebox", String(localized: "ライブラリ（アーカイブ・履歴・ダウンロード）"), size: 30)
    /// その右：ダウンロードがあったときだけ出す
    let downloadsButton = DownloadsButton()
    var onAdd: (() -> Void)?
    var onLibrary: (() -> Void)?
    /// 右クリックで出す、その Space のメニュー（区切り線の右クリックと同じ。Arc と同じ）
    var menuProvider: ((UUID) -> NSMenu?)?
    /// スクロールの位置の見張り（窓を閉じたら外す）
    private var boundsObserver: NSObjectProtocol?

    init(browser: WindowBrowser) {
        self.browser = browser
        super.init(frame: .zero)
        stack.orientation = .horizontal
        stack.spacing = 0
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        scroll.hasVerticalScroller = false
        scroll.verticalScrollElasticity = .none
        scroll.horizontalScrollElasticity = .allowed
        scroll.documentView = stack
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.wantsLayer = true
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        scroll.contentView.postsBoundsChangedNotifications = true
        boundsObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView,
                                                                queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateFade() }
        }
        addButton.restingAlpha = 0.85
        addButton.onClick = { [weak self] in self?.onAdd?() }
        libraryButton.restingAlpha = 0.85
        libraryButton.onClick = { [weak self] in self?.onLibrary?() }
        addSubview(libraryButton)
        addSubview(scroll)
        addSubview(addButton)
        addSubview(downloadsButton)
        downloadsButton.isHidden = true
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 46),
            scroll.centerXAnchor.constraint(equalTo: centerXAnchor).withPriority(.defaultHigh),
            scroll.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -2),
            scroll.heightAnchor.constraint(equalToConstant: 30),
            scroll.leadingAnchor.constraint(greaterThanOrEqualTo: downloadsButton.trailingAnchor, constant: 4),
            scroll.leadingAnchor.constraint(greaterThanOrEqualTo: libraryButton.trailingAnchor, constant: 4),
            libraryButton.leadingAnchor.constraint(equalTo: leadingAnchor),
            libraryButton.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            scroll.trailingAnchor.constraint(lessThanOrEqualTo: addButton.leadingAnchor, constant: -4),
            addButton.trailingAnchor.constraint(equalTo: trailingAnchor),
            addButton.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            downloadsButton.leadingAnchor.constraint(equalTo: libraryButton.trailingAnchor, constant: 2),
            downloadsButton.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
        ])
        // 全部が収まるなら印の数ぶんの幅（真ん中に寄る）。収まらなければ左右の制約で縮み、スクロールする
        scrollWidth = scroll.widthAnchor.constraint(equalToConstant: 0)
        scrollWidth.priority = .defaultHigh - 1
        scrollWidth.isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    isolated deinit {
        if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
    }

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
        let slot = spaces.contains { SpaceIcon($0.icon) != nil } ? Self.iconWidth : Self.dotWidth
        for (dot, space) in zip(dots, spaces) {
            dot.id = space.id
            dot.icon = SpaceIcon(space.icon)
            dot.width.constant = slot
            dot.isActive = space.id == browser.state.activeSpaceID
            dot.toolTip = space.name
            dot.setAccessibilityLabel("Space「\(space.name)」")
            dot.needsDisplay = true
        }
        let width = slot * CGFloat(spaces.count)
        stack.frame = NSRect(x: 0, y: 0, width: width, height: 30)
        scrollWidth.constant = width
        layoutSubtreeIfNeeded()
        // 今の Space の印が見えるようにする
        if let active = dots.first(where: \.isActive) {
            let visible = scroll.contentView.bounds
            let target = active.frame.insetBy(dx: -slot, dy: 0)
            if target.minX < visible.minX || target.maxX > visible.maxX {
                stack.scrollToVisible(target)
            }
        }
        updateFade()
        addButton.needsDisplay = true
        libraryButton.needsDisplay = true
        downloadsButton.render()
    }

    override func layout() {
        super.layout()
        updateFade()
    }

    /// はみ出している側の端を薄くする（全部見えているときは何もしない）
    private func updateFade() {
        let visible = scroll.contentView.bounds
        let content = stack.frame.width
        guard content > visible.width + 1, visible.width > 0 else { scroll.layer?.mask = nil; return }
        let edge = min(0.25, 16 / visible.width)
        let left = visible.minX > 1, right = visible.maxX < content - 1
        fade.frame = scroll.bounds
        fade.colors = [left ? NSColor.clear.cgColor : NSColor.black.cgColor, NSColor.black.cgColor, NSColor.black.cgColor, right ? NSColor.clear.cgColor : NSColor.black.cgColor]
        fade.locations = [0, NSNumber(value: edge), NSNumber(value: 1 - edge), 1]
        scroll.layer?.mask = fade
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

    fileprivate func menu(for dot: Dot) -> NSMenu? { dot.id.flatMap { menuProvider?($0) } }

    @MainActor
    fileprivate final class Dot: HoverView {
        weak var switcher: SpaceSwitcher?
        var id: UUID?
        var isActive = false
        var icon: SpaceIcon?
        private(set) var width: NSLayoutConstraint!
        private var isDropTarget = false { didSet { needsDisplay = true } }

        override init(frame: NSRect) {
            super.init(frame: frame)
            registerForDraggedTypes([.vamosItem])
            setAccessibilityRole(.button)
            translatesAutoresizingMaskIntoConstraints = false
            let width = widthAnchor.constraint(equalToConstant: SpaceSwitcher.dotWidth)
            NSLayoutConstraint.activate([width, heightAnchor.constraint(equalToConstant: 30)])
            self.width = width
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override var mouseDownCanMoveWindow: Bool { false }
        override func accessibilityPerformPress() -> Bool { switcher?.clicked(self); return true }

        override func draw(_ dirtyRect: NSRect) {
            let colors = themeColors
            if isHovered || isDropTarget {
                (isDropTarget ? colors.press : colors.hover).setFill()
                NSBezierPath(roundedRect: bounds, xRadius: Theme.buttonRadius, yRadius: Theme.buttonRadius).fill()
            }
            if let icon {
                // アイコン：今の Space は濃く、ほかは薄く（絵文字も同じく薄める）
                let alpha: CGFloat = isActive ? 1 : (isHovered ? 0.75 : 0.45)
                guard let context = NSGraphicsContext.current?.cgContext else { return }
                context.saveGState()
                context.setAlpha(alpha)
                icon.draw(in: bounds, size: 14, color: colors.fg)
                context.restoreGState()
                return
            }
            let side: CGFloat = isActive ? 8 : 7
            let rect = NSRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
            colors.fg.withAlphaComponent(isActive ? 0.9 : (isHovered ? 0.6 : 0.3)).setFill()
            NSBezierPath(ovalIn: rect).fill()
        }

        override func mouseUp(with event: NSEvent) {
            if bounds.contains(convert(event.locationInWindow, from: nil)) { switcher?.clicked(self) }
        }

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

/// 横だけにスクロールする欄。マウスのホイール（縦の回転）も横の移動として受ける
@MainActor
private final class WheelScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        guard abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX), event.phase.isEmpty, event.momentumPhase.isEmpty else {
            return super.scrollWheel(with: event)
        }
        // マウスのホイール：縦の量で横へ動かす
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 12
        let maxX = max(0, (documentView?.frame.width ?? 0) - contentView.bounds.width)
        let x = min(maxX, max(0, contentView.bounds.origin.x - delta))
        contentView.scroll(to: NSPoint(x: x, y: 0))
        reflectScrolledClipView(contentView)
    }
}
