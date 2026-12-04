import AppKit

/// サイドバーの最下部の Space の切り替え欄（9.2）。Arc と同じく、Space ごとの小さな印を並べ、今の Space だけを濃く出す。
/// 今の Space の印はいつも真ん中に来る。切り替えると、上の中身が滑るのと同じ長さと速さで列が横に滑る。
/// 欄からはみ出した側の端は薄くする。ホイールで列を横に動かして、隠れた印も選べる（次に描き直すと真ん中へ戻る）。
/// 右端の「＋」で Space を作る。項目をドラッグして印に落とすと、その Space へ移る
@MainActor
final class SpaceSwitcher: NSView {
    private let browser: WindowBrowser
    private let stack = NSStackView()
    /// 印の列を切り抜く欄。真ん中は切り替え欄の真ん中と同じ
    private let clip = WheelClipView()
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
    /// 前に描いたときの今の Space（変わったときだけ滑らせる）
    private var centeredSpaceID: UUID?
    /// ホイールで動かした分（描き直すと 0 に戻る）
    private var wheelOffset: CGFloat = 0
    /// ダウンロードのボタンが出ているときだけ、その右から欄を始める（隠れているのに場所を取らない）
    private lazy var afterDownloads = clip.leadingAnchor.constraint(greaterThanOrEqualTo: downloadsButton.trailingAnchor, constant: 4)

    init(browser: WindowBrowser) {
        self.browser = browser
        super.init(frame: .zero)
        stack.orientation = .horizontal
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = true
        stack.wantsLayer = true
        clip.wantsLayer = true
        clip.layer?.masksToBounds = true
        clip.translatesAutoresizingMaskIntoConstraints = false
        clip.addSubview(stack)
        clip.onWheel = { [weak self] delta in self?.wheel(delta) }
        clip.onLayout = { [weak self] in self?.place(animated: false) }
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        addButton.restingAlpha = 0.85
        addButton.onClick = { [weak self] in self?.onAdd?() }
        libraryButton.restingAlpha = 0.85
        libraryButton.onClick = { [weak self] in self?.onLibrary?() }
        addSubview(libraryButton)
        addSubview(clip)
        addSubview(addButton)
        addSubview(downloadsButton)
        downloadsButton.isHidden = true
        downloadsButton.onShownChange = { [weak self] in
            guard let self else { return }
            self.afterDownloads.isActive = !self.downloadsButton.isHidden
            self.layoutSubtreeIfNeeded()
        }
        // 欄は左右のボタンのあいだでいちばん広く、真ん中は切り替え欄の真ん中
        let wide = clip.widthAnchor.constraint(equalTo: widthAnchor)
        wide.priority = .defaultHigh
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 46),
            clip.centerXAnchor.constraint(equalTo: centerXAnchor),
            clip.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -2),
            clip.heightAnchor.constraint(equalToConstant: 30),
            wide,
            clip.leadingAnchor.constraint(greaterThanOrEqualTo: libraryButton.trailingAnchor, constant: 4),
            libraryButton.leadingAnchor.constraint(equalTo: leadingAnchor),
            libraryButton.centerYAnchor.constraint(equalTo: clip.centerYAnchor),
            clip.trailingAnchor.constraint(lessThanOrEqualTo: addButton.leadingAnchor, constant: -4),
            addButton.trailingAnchor.constraint(equalTo: trailingAnchor),
            addButton.centerYAnchor.constraint(equalTo: clip.centerYAnchor),
            downloadsButton.leadingAnchor.constraint(equalTo: libraryButton.trailingAnchor, constant: 2),
            downloadsButton.centerYAnchor.constraint(equalTo: clip.centerYAnchor),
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
        let slot = spaces.contains { SpaceIcon($0.icon) != nil } ? Self.iconWidth : Self.dotWidth
        for (dot, space) in zip(dots, spaces) {
            // 並びが変わって別の Space の印になったときは、動かさずに置き直す
            let same = dot.id == space.id
            dot.id = space.id
            dot.icon = SpaceIcon(space.icon)
            dot.width.constant = slot
            dot.setActive(space.id == browser.state.activeSpaceID, animated: same)
            dot.toolTip = space.name
            dot.setAccessibilityLabel("Space「\(space.name)」")
            dot.needsDisplay = true
        }
        downloadsButton.render()
        stack.frame.size = NSSize(width: slot * CGFloat(spaces.count), height: 30)
        stack.layoutSubtreeIfNeeded()
        layoutSubtreeIfNeeded()
        // 今の Space が変わったときだけ滑らせる（ほかの描き直しでは、その場で真ん中へ戻すだけ）
        let active = browser.state.activeSpaceID
        let switched = centeredSpaceID != nil && centeredSpaceID != active
        centeredSpaceID = active
        wheelOffset = 0
        place(animated: switched)
        addButton.needsDisplay = true
        libraryButton.needsDisplay = true
    }

    /// 列の左端の位置：今の Space の印の真ん中が欄の真ん中に来るように（ホイールで動かした分を足す）
    private func targetOrigin() -> CGFloat {
        let dots = stack.arrangedSubviews.compactMap { $0 as? Dot }
        guard let index = dots.firstIndex(where: \.isActive), !dots.isEmpty else { return (clip.bounds.width - stack.frame.width) / 2 }
        let slot = stack.frame.width / CGFloat(dots.count)
        return (clip.bounds.midX - (CGFloat(index) + 0.5) * slot + wheelOffset).rounded()
    }

    private func place(animated: Bool) {
        let x = targetOrigin()
        let origin = NSPoint(x: x, y: (clip.bounds.height - stack.frame.height) / 2)
        if animated, !Theme.reduceMotion, window != nil, stack.frame.origin != origin {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Dot.duration
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 1, 0.5, 1)
                context.allowsImplicitAnimation = true
                stack.animator().setFrameOrigin(origin)
            }
        } else if stack.frame.origin != origin {
            stack.layer?.removeAllAnimations()
            stack.setFrameOrigin(origin)
        }
        updateFade(origin: x)
    }

    /// ホイール：列を横に動かす。どちらの端の印も、欄の真ん中までは来られる
    private func wheel(_ delta: CGFloat) {
        let dots = stack.arrangedSubviews.compactMap { $0 as? Dot }
        guard let index = dots.firstIndex(where: \.isActive), dots.count > 1 else { return }
        let slot = stack.frame.width / CGFloat(dots.count)
        let lower = -CGFloat(dots.count - 1 - index) * slot, upper = CGFloat(index) * slot
        wheelOffset = min(upper, max(lower, wheelOffset + delta))
        place(animated: false)
    }

    /// はみ出している側の端を薄くする（全部見えているときは何もしない）
    private func updateFade(origin x: CGFloat) {
        let width = clip.bounds.width
        guard width > 0 else { return }
        let left = x < -1, right = x + stack.frame.width > width + 1
        guard left || right else { clip.layer?.mask = nil; return }
        let edge = min(0.25, 16 / width)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = clip.bounds
        fade.colors = [left ? NSColor.clear.cgColor : NSColor.black.cgColor, NSColor.black.cgColor, NSColor.black.cgColor, right ? NSColor.clear.cgColor : NSColor.black.cgColor]
        fade.locations = [0, NSNumber(value: edge), NSNumber(value: 1 - edge), 1]
        CATransaction.commit()
        clip.layer?.mask = fade
    }

    /// 試験用：今の Space の印の真ん中と、切り替え欄の真ん中のずれ
    var activeOffset: CGFloat? {
        guard let dot = stack.arrangedSubviews.compactMap({ $0 as? Dot }).first(where: \.isActive) else { return nil }
        return clip.convert(NSPoint(x: stack.frame.minX + dot.frame.midX, y: 0), to: self).x - bounds.midX
    }

    /// 試験用：印の移り変わりを `now` の時刻まで進める
    func advanceAnimations(to now: CFTimeInterval) {
        for dot in stack.arrangedSubviews.compactMap({ $0 as? Dot }) { dot.advance(to: now) }
    }

    /// 試験用：印ごとの今の Space らしさ（0〜1）
    var emphases: [CGFloat] { stack.arrangedSubviews.compactMap { ($0 as? Dot)?.emphasis } }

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
        private(set) var isActive = false
        var icon: SpaceIcon?
        /// 今の Space らしさ（0〜1）。切り替えたら、上の中身が滑るのと同じ長さと速さの変化で移す（SidebarView.slide）
        private(set) var emphasis: CGFloat = 0
        /// `start` は最初のこまを描くときに決める（切り替えた直後は描き直しで混むので、そこで途中まで飛ばさない。上の中身の滑りと同じ）
        private var transition: (from: CGFloat, to: CGFloat, start: CFTimeInterval?)?
        private var link: CADisplayLink?
        static let duration: CFTimeInterval = 0.32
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

        /// 今の Space になった・外れた。`animated` なら滑らかに濃さと大きさを移す
        func setActive(_ active: Bool, animated: Bool) {
            let changed = active != isActive
            isActive = active
            let target: CGFloat = active ? 1 : 0
            guard animated, window != nil, !Theme.reduceMotion else { return stop(at: target) }
            // 変わっていなければ、動いている途中ならそのまま続ける
            guard changed else {
                if transition == nil { stop(at: target) }
                return
            }
            transition = (emphasis, target, nil)
            if link == nil {
                let link = displayLink(target: self, selector: #selector(step(_:)))
                link.add(to: .main, forMode: .common)
                self.link = link
            }
        }

        private func stop(at value: CGFloat) {
            link?.invalidate()
            link = nil
            transition = nil
            emphasis = value
            needsDisplay = true
        }

        @objc private func step(_ link: CADisplayLink) { advance(to: CACurrentMediaTime()) }

        /// 1 こま進める（`now` は CACurrentMediaTime の時刻。試験では時刻を渡して進める）
        func advance(to now: CFTimeInterval) {
            guard var transition else { return stop(at: isActive ? 1 : 0) }
            if transition.start == nil {
                transition.start = now
                self.transition = transition
            }
            let t = min(1, max(0, now - (transition.start ?? now)) / Self.duration)
            emphasis = transition.from + (transition.to - transition.from) * SpaceSwitcherEase.value(t)
            needsDisplay = true
            if t >= 1 { stop(at: transition.to) }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { stop(at: isActive ? 1 : 0) }
        }

        override func accessibilityPerformPress() -> Bool { switcher?.clicked(self); return true }

        override func draw(_ dirtyRect: NSRect) {
            let colors = themeColors
            if isHovered || isDropTarget {
                (isDropTarget ? colors.press : colors.hover).setFill()
                NSBezierPath(roundedRect: bounds, xRadius: Theme.buttonRadius, yRadius: Theme.buttonRadius).fill()
            }
            if let icon {
                // アイコン：今の Space は濃く、ほかは薄く（絵文字も同じく薄める）
                let rest: CGFloat = isHovered ? 0.75 : 0.45
                let alpha = rest + (1 - rest) * emphasis
                guard let context = NSGraphicsContext.current?.cgContext else { return }
                context.saveGState()
                context.setAlpha(alpha)
                icon.draw(in: bounds, size: 14, color: colors.fg)
                context.restoreGState()
                return
            }
            let side: CGFloat = 7 + emphasis
            let rect = NSRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
            let rest: CGFloat = isHovered ? 0.6 : 0.3
            colors.fg.withAlphaComponent(rest + (0.9 - rest) * emphasis).setFill()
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

/// SidebarView.slide と同じ速さの変化（cubic-bezier(0.25, 1, 0.5, 1)）。初めに速く、終わりにゆっくり
enum SpaceSwitcherEase {
    static func value(_ x: Double) -> Double {
        if x <= 0 { return 0 }
        if x >= 1 { return 1 }
        let (x1, y1, x2, y2) = (0.25, 1.0, 0.5, 1.0)
        func bezier(_ t: Double, _ a: Double, _ b: Double) -> Double {
            let u = 1 - t
            return 3 * u * u * t * a + 3 * u * t * t * b + t * t * t
        }
        // x から t を二分法で求める（x(t) は増えるだけ）
        var lo = 0.0, hi = 1.0
        for _ in 0..<24 {
            let mid = (lo + hi) / 2
            if bezier(mid, x1, x2) < x { lo = mid } else { hi = mid }
        }
        return bezier((lo + hi) / 2, y1, y2)
    }
}

/// 印の列を切り抜く欄。縦のホイールを列の横の移動として渡す
@MainActor
private final class WheelClipView: NSView {
    var onWheel: ((CGFloat) -> Void)?
    var onLayout: (() -> Void)?
    private var lastWidth: CGFloat = 0

    override var mouseDownCanMoveWindow: Bool { true }

    override func layout() {
        super.layout()
        if bounds.width != lastWidth {
            lastWidth = bounds.width
            onLayout?()
        }
    }

    override func scrollWheel(with event: NSEvent) {
        // 横向きの動き（トラックパッドの 2 本指の横スワイプ）は、サイドバーの Space の切り替えに回す
        guard abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX) else { return super.scrollWheel(with: event) }
        onWheel?(event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 12)
    }
}
