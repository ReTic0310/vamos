import AppKit

/// 色と寸法。Space の色はサイドバーの背景の色味と、Web 表示の周りの余白にだけ使う（9.2）。
/// ほかは白（ダークでは淡い白）の濃さだけで区別し、色数を増やさない
@MainActor
enum Theme {
    static let rowHeight: CGFloat = 32
    static let cornerRadius: CGFloat = 8
    static let webCornerRadius: CGFloat = 10
    static let margin: CGFloat = 8
    static let quick: TimeInterval = 0.15
    static let slide: TimeInterval = 0.2

    static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    /// Space の色から作る、ウィンドウの地の色
    static func background(_ hex: String, _ appearance: NSAppearance) -> NSColor {
        let base = NSColor(hex: hex) ?? .gray
        return isDark(appearance)
            ? base.blended(withFraction: 0.72, of: NSColor(white: 0.08, alpha: 1)) ?? base
            : base.blended(withFraction: 0.5, of: .white) ?? base
    }

    enum Fill { case hover, selected, control }

    /// 行・タイル・ドメインの枠の塗り
    static func fill(_ kind: Fill, _ appearance: NSAppearance) -> NSColor {
        let dark = isDark(appearance)
        switch kind {
        case .hover: return NSColor(white: 1, alpha: dark ? 0.07 : 0.35)
        case .selected: return NSColor(white: 1, alpha: dark ? 0.16 : 0.85)
        case .control: return NSColor(white: 1, alpha: dark ? 0.08 : 0.45)
        }
    }

    /// 短いアニメーション。「視差効果を減らす」の設定では動かさない（10.3）
    static func animate(_ duration: TimeInterval, _ changes: @escaping () -> Void, completion: (@MainActor () -> Void)? = nil) {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            changes()
            completion?()
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            context.allowsImplicitAnimation = true
            changes()
        }, completionHandler: { MainActor.assumeIsolated { completion?() } })
    }
}

/// 押せる面の共通の作り：ホバーで淡く塗る
@MainActor
class HoverView: NSView {
    var isHovered = false { didSet { if oldValue != isHovered { hoverChanged() } } }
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
    func hoverChanged() { needsDisplay = true }
}
