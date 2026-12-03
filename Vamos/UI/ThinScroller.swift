import AppKit

/// 細いスクロールバー（10.3）。溝を描かず、つまみだけを細い角丸で描く。
/// 「スクロールバーを常に表示」の設定やマウスをつないだときも、重ねる型（overlay）のままにする
@MainActor
final class ThinScroller: NSScroller {
    override class var isCompatibleWithOverlayScrollers: Bool { true }

    override class func scrollerWidth(for controlSize: NSControl.ControlSize, scrollerStyle: NSScroller.Style) -> CGFloat { 10 }

    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {}

    override func draw(_ dirtyRect: NSRect) {
        drawKnob()
    }

    override func drawKnob() {
        let knob = rect(for: .knob)
        guard knob.height > 0 else { return }
        let width: CGFloat = isHovered ? 6 : 4
        let path = NSRect(x: knob.maxX - width - 2, y: knob.minY + 2, width: width, height: max(0, knob.height - 4))
        Theme.colors.fg.withAlphaComponent(isHovered ? 0.42 : 0.26).setFill()
        NSBezierPath(roundedRect: path, xRadius: width / 2, yRadius: width / 2).fill()
    }

    private var isHovered = false { didSet { needsDisplay = true } }
    private var area: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        self.area = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    /// スクロールバーの型の変化の見張り。スクロールバーと一緒に外す（ライブラリを開くたびに見張りが溜まらない）
    fileprivate var styleObserver: NSObjectProtocol?

    isolated deinit {
        if let styleObserver { NotificationCenter.default.removeObserver(styleObserver) }
    }
}

extension NSScrollView {
    /// 細いスクロールバーを付け、システムの設定が変わっても重ねる型のままにする
    @MainActor
    func useThinScroller() {
        let scroller = ThinScroller()
        scroller.scrollerStyle = .overlay
        verticalScroller = scroller
        hasVerticalScroller = true
        hasHorizontalScroller = false
        autohidesScrollers = true
        scrollerStyle = .overlay
        scroller.styleObserver = NotificationCenter.default.addObserver(forName: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scrollerStyle = .overlay }
        }
    }
}
