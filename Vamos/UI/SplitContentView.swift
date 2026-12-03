import AppKit

/// 分割（F-20、9.13）。2 つのタブを左右に並べる。Arc と同じく、角を丸めた 2 枚の板を間を空けて置く。
/// 操作の対象の側は細い枠で示し、もう一方の上にはそのドメインを小さく常に出す。間をドラッグすると幅を変えられる
@MainActor
final class SplitContentView: NSView {
    static let gap: CGFloat = 8

    private(set) var leftView: NSView
    private(set) var rightView: NSView
    private let panes = [Pane(), Pane()]
    private let handle = DividerHandle()
    var ratio: Double = 0.5 { didSet { needsLayout = true } }
    /// 板をクリックした（その側を操作の対象にする）
    var onActivate: ((Split.Side) -> Void)?
    /// 仕切りを動かし終えた
    var onRatioChange: ((Double) -> Void)?

    init(left: NSView, right: NSView) {
        leftView = left
        rightView = right
        super.init(frame: .zero)
        for (index, pane) in panes.enumerated() {
            addSubview(pane)
            let click = NSClickGestureRecognizer(target: self, action: #selector(paneClicked(_:)))
            // ページへのクリックを遅らせない（認識だけして、そのままページにも届ける）
            click.delaysPrimaryMouseButtonEvents = false
            pane.addGestureRecognizer(click)
            pane.tag = index
        }
        addSubview(handle)
        handle.onDrag = { [weak self] x, done in
            guard let self, self.bounds.width > Self.gap else { return }
            self.ratio = min(0.8, max(0.2, Double(x / self.bounds.width)))
            self.layoutSubtreeIfNeeded()
            if done { self.onRatioChange?(self.ratio) }
        }
        panes[0].setContent(left)
        panes[1].setContent(right)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// 載せるタブの表示を入れ替える（同じなら何もしない）
    func setViews(left: NSView, right: NSView) {
        // 1 枚表示へ移したあと戻ってきたときも、載せ直す（ビューの親は 1 つだけ）
        if left !== leftView || !panes[0].holds(left) { leftView = left; panes[0].setContent(left) }
        if right !== rightView || !panes[1].holds(right) { rightView = right; panes[1].setContent(right) }
    }

    /// 対象の側と、もう一方に出すドメイン
    func render(active: Split.Side, leftDomain: NSAttributedString, rightDomain: NSAttributedString) {
        panes[0].render(isActive: active == .left, domain: leftDomain)
        panes[1].render(isActive: active == .right, domain: rightDomain)
    }

    override func layout() {
        super.layout()
        let usable = max(0, bounds.width - Self.gap)
        let leftWidth = (usable * ratio).rounded()
        panes[0].frame = NSRect(x: 0, y: 0, width: leftWidth, height: bounds.height)
        panes[1].frame = NSRect(x: leftWidth + Self.gap, y: 0, width: usable - leftWidth, height: bounds.height)
        handle.frame = NSRect(x: leftWidth, y: 0, width: Self.gap, height: bounds.height)
    }

    @objc private func paneClicked(_ recognizer: NSClickGestureRecognizer) {
        guard let pane = recognizer.view as? Pane else { return }
        onActivate?(pane.tag == 0 ? .left : .right)
    }

    /// 1 枚の板：角を丸めて切り抜き、影を落とす
    private final class Pane: NSView {
        private var _tag = 0
        override var tag: Int {
            get { _tag }
            set { _tag = newValue }
        }
        private let clip = NSView()
        private let ring = RingView()
        private let domain = DomainLabel()

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.shadowColor = NSColor.black.cgColor
            layer?.shadowRadius = 3
            layer?.shadowOffset = CGSize(width: 0, height: -1)
            clip.wantsLayer = true
            clip.layer?.cornerRadius = Theme.cardRadius
            clip.layer?.cornerCurve = .continuous
            clip.layer?.masksToBounds = true
            clip.layer?.borderWidth = 0.5
            clip.frame = bounds
            clip.autoresizingMask = [.width, .height]
            addSubview(clip)
            ring.frame = bounds
            ring.autoresizingMask = [.width, .height]
            addSubview(ring)
            domain.translatesAutoresizingMaskIntoConstraints = false
            addSubview(domain)
            NSLayoutConstraint.activate([
                domain.centerXAnchor.constraint(equalTo: centerXAnchor),
                domain.topAnchor.constraint(equalTo: topAnchor, constant: 8),
                domain.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -24),
            ])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        func holds(_ view: NSView) -> Bool { view.superview === clip }

        func setContent(_ view: NSView) {
            clip.subviews.forEach { $0.removeFromSuperview() }
            view.frame = clip.bounds
            view.autoresizingMask = [.width, .height]
            clip.addSubview(view)
        }

        func render(isActive: Bool, domain text: NSAttributedString) {
            let colors = Theme.colors
            let light = colors.palette.onLight
            clip.layer?.borderColor = (light ? NSColor.black.withAlphaComponent(0.1) : NSColor.white.withAlphaComponent(0.08)).cgColor
            layer?.shadowOpacity = light ? 0.1 : 0.3
            ring.color = isActive ? colors.accent.withAlphaComponent(0.85) : nil
            domain.isHidden = isActive || text.length == 0
            domain.text = text
        }

        override func layout() {
            super.layout()
            layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: Theme.cardRadius, cornerHeight: Theme.cardRadius, transform: nil)
        }
    }

    /// 対象の側の枠（クリックはページに通す）
    private final class RingView: NSView {
        var color: NSColor? { didSet { needsDisplay = true } }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) {
            guard let color else { return }
            let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: Theme.cardRadius - 1, yRadius: Theme.cardRadius - 1)
            path.lineWidth = 2
            color.setStroke()
            path.stroke()
        }
    }

    /// 対象でない側の上に出すドメイン（小さな札。クリックはページに通す）
    private final class DomainLabel: CardView {
        private let label = NSTextField(labelWithString: "")
        var text = NSAttributedString() { didSet { label.attributedStringValue = text } }

        override init(frame: NSRect) {
            super.init(frame: frame)
            radius = 7
            label.lineBreakMode = .byTruncatingTail
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
                label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
                label.topAnchor.constraint(equalTo: topAnchor, constant: 3),
                label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            ])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    /// 間の仕切り。左右の矢印のポインタで、ドラッグすると幅を変える
    private final class DividerHandle: NSView {
        var onDrag: ((CGFloat, Bool) -> Void)?

        /// 余白をつかむとウィンドウが動く設定（10.1）でも、仕切りではウィンドウを動かさない
        override var mouseDownCanMoveWindow: Bool { false }
        override func mouseDown(with event: NSEvent) {}

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .resizeLeftRight)
        }

        override func mouseDragged(with event: NSEvent) {
            guard let parent = superview else { return }
            onDrag?(parent.convert(event.locationInWindow, from: nil).x - SplitContentView.gap / 2, false)
        }

        override func mouseUp(with event: NSEvent) {
            guard let parent = superview else { return }
            onDrag?(parent.convert(event.locationInWindow, from: nil).x - SplitContentView.gap / 2, true)
        }
    }
}
