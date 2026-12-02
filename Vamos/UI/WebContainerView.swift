import AppKit

/// 表示中のタブの Web 表示を載せるビュー（6.4）。
/// 選んでいるタブがないときは何も載せず、Space の色の面だけを見せる（9.0 の空の表示）。
@MainActor
final class WebContainerView: NSView {
    private(set) var content: NSView?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// 新しいビューを載せてから古いものを外す。順序を逆にしない（白い画面が 1 フレーム見える）。
    /// フォーカスは、外す側がフォーカスを持っていたときだけ載せる側へ移す。
    func show(_ view: NSView?) {
        guard view !== content else { return }
        let old = content
        if let view {
            view.frame = bounds
            view.autoresizingMask = [.width, .height]
            addSubview(view)
        }
        content = view
        let oldHadFocus = old.map { old in (window?.firstResponder as? NSView)?.isDescendant(of: old) ?? false } ?? false
        old?.removeFromSuperview()
        if oldHadFocus, let view {
            window?.makeFirstResponder(view)
        }
    }
}
