import AppKit

/// 表示中のタブの Web 表示を載せる板（6.4）。角を丸め、地から少し浮かせる（Arc と同じ）。
/// 選んでいるタブがないときは何も載せず、Space の色の面だけを見せる（9.0 の空の表示）。
@MainActor
final class WebContainerView: NSView {
    private(set) var content: NSView?
    /// 角で切り抜く内側の面。外側（自分）は影を落とす
    private let clip = NSView()
    /// 何も載せていないときの案内（真ん中に小さく）
    private let hint = NSTextField(labelWithString: "")
    /// サイドバーのタブを左右の半分へ落とすと並べる（分割。9.13。Arc と同じ）。並べられるタブかを問い合わせ、落としたら知らせる
    var canSplit: ((UUID) -> Bool)?
    var onSplitDrop: ((UUID, Split.Side) -> Void)?
    private let dropHint = DropHint()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.12
        layer?.shadowRadius = 3
        layer?.shadowOffset = CGSize(width: 0, height: -1)
        clip.wantsLayer = true
        clip.layer?.cornerRadius = Theme.cardRadius
        clip.layer?.cornerCurve = .continuous
        clip.layer?.masksToBounds = true
        clip.frame = bounds
        clip.autoresizingMask = [.width, .height]
        addSubview(clip)
        hint.translatesAutoresizingMaskIntoConstraints = false
        hint.alignment = .center
        addSubview(hint)
        dropHint.isHidden = true
        addSubview(dropHint)
        registerForDraggedTypes([.vamosItem])
        NSLayoutConstraint.activate([
            hint.centerXAnchor.constraint(equalTo: centerXAnchor),
            hint.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -20),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        layer?.shadowPath = content == nil || isSplit ? nil : CGPath(roundedRect: bounds, cornerWidth: Theme.cardRadius, cornerHeight: Theme.cardRadius, transform: nil)
    }

    // MARK: 分割へ落とす

    private func side(for info: any NSDraggingInfo) -> Split.Side {
        convert(info.draggingLocation, from: nil).x < bounds.midX ? .left : .right
    }

    private func updateDrop(_ info: any NSDraggingInfo) -> NSDragOperation {
        guard let id = SidebarDrag.id(from: info), canSplit?(id) == true else {
            dropHint.isHidden = true
            return []
        }
        let side = side(for: info)
        let half = NSRect(x: side == .left ? 0 : bounds.midX, y: 0, width: bounds.width / 2, height: bounds.height).insetBy(dx: 6, dy: 6)
        if dropHint.isHidden || dropHint.frame != half {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = dropHint.isHidden ? 0 : 0.12
                context.allowsImplicitAnimation = true
                dropHint.frame = half
            }
            dropHint.isHidden = false
            dropHint.render()
        }
        return .link
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { updateDrop(sender) }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { updateDrop(sender) }
    override func draggingExited(_ sender: (any NSDraggingInfo)?) { dropHint.isHidden = true }
    override func draggingEnded(_ sender: any NSDraggingInfo) { dropHint.isHidden = true }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        dropHint.isHidden = true
        guard let id = SidebarDrag.id(from: sender), canSplit?(id) == true else { return false }
        onSplitDrop?(id, side(for: sender))
        return true
    }

    /// 枠の細い線。地の明るさに合わせる
    /// 分割のときは、2 枚の板がそれぞれ枠と影を持つ（外側は透明にする）
    private var isSplit: Bool { content is SplitContentView }

    func render() {
        let light = themeColors.palette.onLight
        clip.layer?.borderWidth = content == nil || isSplit ? 0 : 0.5
        clip.layer?.masksToBounds = !isSplit
        needsLayout = true
        clip.layer?.borderColor = (light ? NSColor.black.withAlphaComponent(0.1) : NSColor.white.withAlphaComponent(0.08)).cgColor
        layer?.shadowOpacity = isSplit ? 0 : light ? 0.1 : 0.3
        hint.isHidden = content != nil
        if content == nil {
            let colors = themeColors
            let text = NSMutableAttributedString(string: "⌘T", attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: colors.fg2,
            ])
            text.append(NSAttributedString(string: String(localized: "  で新しいタブを開く"), attributes: [
                .font: NSFont.systemFont(ofSize: 13), .foregroundColor: colors.fg3,
            ]))
            hint.attributedStringValue = text
        }
    }

    /// 新しいビューを載せてから古いものを外す。順序を逆にしない（白い画面が 1 フレーム見える）。
    /// フォーカスは、外す側がフォーカスを持っていたときだけ載せる側へ移す。
    func show(_ view: NSView?) {
        // 中身が同じでも（タブのない Space どうしの切り替え、起動直後など）、案内と色は描き直す
        // ほかのウィンドウへ移っていた Web 表示が戻ってきたときは、載せ直す（ビューの親は 1 つだけ。9.16）
        guard view !== content || (view != nil && view?.superview !== clip) else { return render() }
        let old = content
        if let view {
            view.frame = clip.bounds
            view.autoresizingMask = [.width, .height]
            clip.addSubview(view)
        }
        content = view
        let oldHadFocus = old.map { old in (window?.firstResponder as? NSView)?.isDescendant(of: old) ?? false } ?? false
        // 分割へ移るとき、古い中身（1 枚で出していたタブ）はもう分割の板へ載せ替えてある。そのときは外さない
        if let old, old !== view, old.superview === clip { old.removeFromSuperview() }
        if oldHadFocus, let view {
            window?.makeFirstResponder(view)
        }
        needsLayout = true
        render()
    }
}

/// 落とす先の半分を示す面（Space の色の濃い色で淡く塗り、細い枠と案内の文字）
@MainActor
private final class DropHint: NSView {
    private let label = NSTextField(labelWithString: String(localized: "ここに並べる"))

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = Theme.cardRadius
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1.5
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func render() {
        let accent = themeColors.accent
        layer?.backgroundColor = accent.withAlphaComponent(0.16).cgColor
        layer?.borderColor = accent.withAlphaComponent(0.7).cgColor
        label.textColor = accent
    }
}
