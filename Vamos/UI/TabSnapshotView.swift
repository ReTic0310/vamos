import AppKit
import WebKit

/// ほかのウィンドウが本物の Web 表示を持っているタブの、写し（9.16。Arc と同じ【実測 2026-12-03】）。
/// 手放したときのページを止まった絵で出し、Space の色を半分ほど重ねて淡くする。文字やボタンは出さない。
/// 写しを撮り終えるまでは、Space の色でぼかした面を出す。押すと本物の Web 表示をこのウィンドウへ移す
@MainActor
final class TabSnapshotView: NSView {
    let tabID: UUID
    /// 写しを撮ったときの URL（URL バーはこれを出したまま止める）
    let url: URL?
    /// 押した（本物をこのウィンドウへ移す）
    var onActivate: (() -> Void)?
    private let imageView = NSImageView()
    private let tint = NSView()
    private let blur = NSVisualEffectView()
    private(set) var hasImage = false

    init(tabID: UUID, url: URL?) {
        self.tabID = tabID
        self.url = url
        super.init(frame: .zero)
        wantsLayer = true
        imageView.imageScaling = .scaleAxesIndependently
        imageView.frame = bounds
        imageView.autoresizingMask = [.width, .height]
        addSubview(imageView)
        blur.blendingMode = .withinWindow
        blur.material = .underPageBackground
        blur.state = .active
        blur.frame = bounds
        blur.autoresizingMask = [.width, .height]
        addSubview(blur)
        tint.wantsLayer = true
        tint.frame = bounds
        tint.autoresizingMask = [.width, .height]
        addSubview(tint)
        setAccessibilityLabel(String(localized: "ほかのウィンドウで表示中のページ"))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Space の色を重ねる（地の色を半分ほどの濃さで）
    func render(color: NSColor) {
        tint.layer?.backgroundColor = color.withAlphaComponent(0.5).cgColor
    }

    /// ページの写しを撮る。撮れたら、ぼかしを外して絵を出す
    func capture(from webView: WKWebView) {
        let configuration = WKSnapshotConfiguration()
        configuration.afterScreenUpdates = false
        webView.takeSnapshot(with: configuration) { [weak self] image, _ in
            MainActor.assumeIsolated {
                guard let self, let image else { return }
                self.show(image)
            }
        }
    }

    func show(_ image: NSImage) {
        imageView.image = image
        hasImage = true
        if Theme.reduceMotion {
            blur.isHidden = true
        } else {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                blur.animator().alphaValue = 0
            } completionHandler: { [weak self] in
                MainActor.assumeIsolated { self?.blur.isHidden = true }
            }
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        onActivate?()
    }

    override func rightMouseDown(with event: NSEvent) {
        onActivate?()
    }
}
