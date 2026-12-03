import AppKit

/// ログインの欄の下に出す、保存したパスワードの候補（9.7）。確認の画面と同じ板（CardView）に、ユーザー名とサイトを並べる。
/// フォーカスは取らない（ページの欄が持ったまま。矢印・Enter・Esc はページ側のスクリプトが受けて、アプリへ送る）
@MainActor
final class PasswordMenuView: CardView {
    struct Row: Equatable {
        var title: String
        var detail: String
    }

    static let maxRows = 6
    private static let rowHeight: CGFloat = 38
    private static let footerHeight: CGFloat = 30
    private static let inset: CGFloat = 5

    var rows: [Row] = [] { didSet { if rows != oldValue { invalidateIntrinsicContentSize(); needsDisplay = true } } }
    /// キーで選んでいる行
    var selected: Int? { didSet { needsDisplay = true } }
    private var hovered: Int? { didSet { if hovered != oldValue { needsDisplay = true } } }
    private var footerHovered = false { didSet { if footerHovered != oldValue { needsDisplay = true } } }
    var onChoose: ((Int) -> Void)?
    var onManage: (() -> Void)?
    /// 選ばずに閉じた（タブを外した、窓の大きさが変わったなど）
    var onDismiss: (() -> Void)?
    private var area: NSTrackingArea?
    /// 見えるようになった時刻。これから `inputDelay` のあいだのクリックは捨てる（ページのボタンを押すつもりのクリックが、
    /// 出たばかりの一覧に落ちて選ばれないように。Chrome と同じ 500ms。9.7）
    private var shownAt: ContinuousClock.Instant?
    static let inputDelay: Duration = .milliseconds(500)

    override init(frame: NSRect) {
        super.init(frame: frame)
        radius = Theme.cardRadius
        setAccessibilityRole(.menu)
        setAccessibilityLabel(String(localized: "保存したパスワード"))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    var preferredHeight: CGFloat {
        Self.inset * 2 + Self.rowHeight * CGFloat(rows.count) + 1 + Self.footerHeight
    }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: preferredHeight) }

    private func rowRect(_ index: Int) -> NSRect {
        NSRect(x: Self.inset, y: Self.inset + Self.rowHeight * CGFloat(index), width: bounds.width - Self.inset * 2, height: Self.rowHeight)
    }

    private var footerRect: NSRect {
        NSRect(x: Self.inset, y: bounds.height - Self.inset - Self.footerHeight, width: bounds.width - Self.inset * 2, height: Self.footerHeight)
    }

    override func draw(_ dirtyRect: NSRect) {
        let colors = themeColors
        for (index, row) in rows.enumerated() {
            let rect = rowRect(index)
            if index == selected || (selected == nil && index == hovered) {
                (index == selected ? colors.press : colors.hover).setFill()
                NSBezierPath(roundedRect: rect, xRadius: Theme.buttonRadius, yRadius: Theme.buttonRadius).fill()
            }
            if let key = Theme.symbol("key.fill", size: 12)?.tinted(colors.fg2) {
                key.draw(in: NSRect(x: rect.minX + 9, y: rect.midY - key.size.height / 2, width: key.size.width, height: key.size.height))
            }
            let textX = rect.minX + 32
            let width = rect.width - 40
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            NSAttributedString(string: row.title, attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: colors.fg, .paragraphStyle: paragraph,
            ]).draw(in: NSRect(x: textX, y: rect.minY + 4, width: width, height: 17))
            NSAttributedString(string: row.detail, attributes: [
                .font: NSFont.systemFont(ofSize: 11), .foregroundColor: colors.fg2, .paragraphStyle: paragraph,
            ]).draw(in: NSRect(x: textX, y: rect.minY + 20, width: width, height: 15))
        }
        colors.divider.setFill()
        NSRect(x: 0, y: footerRect.minY - 1, width: bounds.width, height: 1).fill()
        let footer = footerRect
        if footerHovered {
            colors.hover.setFill()
            NSBezierPath(roundedRect: footer.insetBy(dx: 0, dy: 2), xRadius: Theme.buttonRadius, yRadius: Theme.buttonRadius).fill()
        }
        NSAttributedString(string: String(localized: "パスワードを管理…"), attributes: [
            .font: NSFont.systemFont(ofSize: 12), .foregroundColor: colors.fg2,
        ]).draw(at: NSPoint(x: footer.minX + 10, y: footer.midY - 8))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        self.area = area
    }

    override func mouseMoved(with event: NSEvent) { track(event) }
    override func mouseEntered(with event: NSEvent) { track(event) }

    override func mouseExited(with event: NSEvent) {
        hovered = nil
        footerHovered = false
    }

    private func track(_ event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        hovered = rows.indices.first { rowRect($0).contains(point) }
        footerHovered = footerRect.contains(point)
        if hovered != nil { selected = nil }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        shownAt = window == nil ? nil : .now
    }

    /// 出し直した・動かした：押せるまでの待ちを始め直す（ページが欄を動かして、利用者の押す先に候補を持ってこさせない）
    func restartInputDelay() {
        shownAt = window == nil ? nil : .now
    }

    override func mouseDown(with event: NSEvent) {
        guard let shownAt, ContinuousClock.now - shownAt >= Self.inputDelay else { return }
        let point = convert(event.locationInWindow, from: nil)
        if let index = rows.indices.first(where: { rowRect($0).contains(point) }) {
            onChoose?(index)
        } else if footerRect.contains(point) {
            onManage?()
        }
    }

    /// 選ばずに閉じる
    func dismiss() {
        let handler = onDismiss
        onDismiss = nil
        removeFromSuperview()
        handler?()
    }
}
