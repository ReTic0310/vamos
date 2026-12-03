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

    /// 枠の細い線。地の明るさに合わせる
    /// 分割のときは、2 枚の板がそれぞれ枠と影を持つ（外側は透明にする）
    private var isSplit: Bool { content is SplitContentView }

    func render() {
        let light = Theme.colors.palette.onLight
        clip.layer?.borderWidth = content == nil || isSplit ? 0 : 0.5
        clip.layer?.masksToBounds = !isSplit
        needsLayout = true
        clip.layer?.borderColor = (light ? NSColor.black.withAlphaComponent(0.1) : NSColor.white.withAlphaComponent(0.08)).cgColor
        layer?.shadowOpacity = isSplit ? 0 : light ? 0.1 : 0.3
        hint.isHidden = content != nil
        if content == nil {
            let colors = Theme.colors
            let text = NSMutableAttributedString(string: "⌘T", attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: colors.fg2,
            ])
            text.append(NSAttributedString(string: "  で新しいタブを開く", attributes: [
                .font: NSFont.systemFont(ofSize: 13), .foregroundColor: colors.fg3,
            ]))
            hint.attributedStringValue = text
        }
    }

    /// 新しいビューを載せてから古いものを外す。順序を逆にしない（白い画面が 1 フレーム見える）。
    /// フォーカスは、外す側がフォーカスを持っていたときだけ載せる側へ移す。
    func show(_ view: NSView?) {
        // 中身が同じでも（タブのない Space どうしの切り替え、起動直後など）、案内と色は描き直す
        guard view !== content else { return render() }
        let old = content
        if let view {
            view.frame = clip.bounds
            view.autoresizingMask = [.width, .height]
            clip.addSubview(view)
        }
        content = view
        let oldHadFocus = old.map { old in (window?.firstResponder as? NSView)?.isDescendant(of: old) ?? false } ?? false
        // 分割へ移るとき、古い中身（1 枚で出していたタブ）はもう分割の板へ載せ替えてある。そのときは外さない
        if let old, old.superview === clip { old.removeFromSuperview() }
        if oldHadFocus, let view {
            window?.makeFirstResponder(view)
        }
        needsLayout = true
        render()
    }
}
