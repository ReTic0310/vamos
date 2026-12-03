import AppKit
import WebKit

/// タブ 1 つ分の表示。Web 表示と、その上に重ねるアプリの画面（確認、読み込みの失敗）を持つ。
/// 確認はタブに属するので、タブを切り替えると一緒に隠れ、戻ると再び見える。
@MainActor
final class TabView: NSView {
    let webView: VamosWebView
    private var errorView: NSView?
    private var current: PromptView?
    private var queue: [(PromptView.Spec, CheckedContinuation<PromptView.Answer, Never>)] = []
    /// リンクの行き先の札。ふだんは左下、ポインタが重なるときは右下
    private let linkStatus = LinkStatusView()
    private var linkLeading: NSLayoutConstraint!
    private var linkTrailing: NSLayoutConstraint!
    private var swipe: SwipeNavigator?

    init(webView: VamosWebView) {
        self.webView = webView
        super.init(frame: .zero)
        webView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: trailingAnchor),
            webView.topAnchor.constraint(equalTo: topAnchor),
            webView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        linkStatus.translatesAutoresizingMaskIntoConstraints = false
        addSubview(linkStatus, positioned: .above, relativeTo: webView)
        linkLeading = linkStatus.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.linkInset)
        linkTrailing = linkStatus.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.linkInset)
        NSLayoutConstraint.activate([
            linkLeading,
            linkStatus.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.linkInset),
            linkStatus.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.6),
        ])
        let swipe = SwipeNavigator(host: self, webView: webView)
        webView.swipe = swipe
        self.swipe = swipe
    }

    private static let linkInset: CGFloat = 6

    /// 最後に表示した、または表示から外れた時刻（自動アンロードの順番。9.4）
    private(set) var lastUsed = Date()

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        lastUsed = Date()
        if window == nil {
            linkStatus.hideNow()
            passwordMenu?.dismiss()
        }
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        // 欄の位置がずれるので、パスワードの候補は閉じる
        if oldSize != bounds.size { passwordMenu?.dismiss() }
    }

    // MARK: - パスワードの候補（9.7）

    private weak var passwordMenu: PasswordMenuView?

    /// 欄（一番上の枠のビューポートでの位置。CSS の px）の下に出す。下に入らなければ上に出す
    func showPasswordMenu(_ menu: PasswordMenuView, fieldRect: CGRect) {
        if passwordMenu !== menu { passwordMenu?.dismiss() }
        let fieldRect = Self.sanitizedFieldRect(fieldRect)
        let scale = webView.pageZoom * webView.magnification
        var field = CGRect(x: fieldRect.minX * scale, y: fieldRect.minY * scale, width: fieldRect.width * scale, height: fieldRect.height * scale)
        if !webView.isFlipped { field.origin.y = webView.bounds.height - field.maxY }
        field = convert(field, from: webView)
        let width = min(max(field.width, 260), 380, bounds.width - 16)
        let height = menu.preferredHeight
        let x = min(max(field.minX, 8), bounds.width - width - 8)
        let below = isFlipped ? field.maxY + 4 : field.minY - 4 - height
        let above = isFlipped ? field.minY - 4 - height : field.maxY + 4
        let fitsBelow = isFlipped ? below + height <= bounds.height - 8 : below >= 8
        menu.translatesAutoresizingMaskIntoConstraints = true
        // 位置はページが知らせた値なので、タブの表示の外（サイドバーや URL バーの上）には出さない
        let y = min(max(fitsBelow ? below : above, 8), max(8, bounds.height - height - 8))
        let frame = NSRect(x: x, y: y, width: width, height: height)
        let moved = menu.frame != frame
        menu.frame = frame
        if menu.superview !== self { addSubview(menu, positioned: .above, relativeTo: webView) } else if moved { menu.restartInputDelay() }
        menu.needsDisplay = true
        passwordMenu = menu
    }

    /// ページの知らせた欄の位置の上限（CSS の px）。これより遠い値は、この範囲に収める
    nonisolated static let maxFieldCoordinate: CGFloat = 1_000_000

    /// ページが知らせた欄の位置を、描ける値にする。NaN・無限大は 0 に、極端な値は範囲に、負の幅・高さは 0 にする
    /// （`min`・`max` は NaN を除かず、NaN の frame は CALayer の例外で落ちる）
    nonisolated static func sanitizedFieldRect(_ rect: CGRect) -> CGRect {
        func clean(_ value: CGFloat, lower: CGFloat) -> CGFloat {
            value.isFinite ? min(max(value, lower), maxFieldCoordinate) : 0
        }
        // CGRect は負の幅を正すので、元の 4 つの値を直接見る
        return CGRect(x: clean(rect.origin.x, lower: -maxFieldCoordinate), y: clean(rect.origin.y, lower: -maxFieldCoordinate),
                      width: clean(rect.size.width, lower: 0), height: clean(rect.size.height, lower: 0))
    }

    // MARK: - 拡大率の一時表示（9.0）

    private var zoomHUD: NSTextField?
    private var zoomHUDTask: Task<Void, Never>?

    /// ⌘+ などで変えたとき、上の中央に「125%」を少しだけ出す（URL バーを隠していても分かるように）
    func showZoom(_ value: Double) {
        let hud: NSTextField
        if let zoomHUD { hud = zoomHUD } else {
            hud = NSTextField(labelWithString: "")
            hud.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
            hud.textColor = .white
            hud.alignment = .center
            hud.wantsLayer = true
            hud.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.62).cgColor
            hud.layer?.cornerRadius = 9
            hud.layer?.cornerCurve = .continuous
            hud.translatesAutoresizingMaskIntoConstraints = false
            hud.setAccessibilityElement(false)
            addSubview(hud, positioned: .above, relativeTo: webView)
            NSLayoutConstraint.activate([
                hud.centerXAnchor.constraint(equalTo: centerXAnchor),
                hud.topAnchor.constraint(equalTo: topAnchor, constant: 18),
                hud.widthAnchor.constraint(greaterThanOrEqualToConstant: 76),
                hud.heightAnchor.constraint(equalToConstant: 34),
            ])
            zoomHUD = hud
        }
        hud.stringValue = SiteZoom.percent(value)
        hud.alphaValue = 1
        zoomHUDTask?.cancel()
        zoomHUDTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled, let self, let hud = self.zoomHUD else { return }
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.25
                hud.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.zoomHUD?.alphaValue == 0 else { return }
                    self.zoomHUD?.removeFromSuperview()
                    self.zoomHUD = nil
                }
            })
        }
    }

    /// 一時表示が出ているか（テスト用）
    var zoomHUDText: String? { zoomHUD?.stringValue }

    // MARK: - リンクの行き先

    /// 空なら消す。札がポインタの下に来るときは反対の隅へ寄せる
    func showLink(_ href: String?, immediately: Bool = false) {
        guard let href, !href.isEmpty, window != nil else {
            if immediately { linkStatus.hideNow() } else { linkStatus.show(nil) }
            return
        }
        linkStatus.show(href)
        layoutSubtreeIfNeeded()
        guard let window else { return }
        let mouse = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let size = linkStatus.fittingSize
        let leftFrame = NSRect(x: Self.linkInset, y: isFlipped ? bounds.height - Self.linkInset - size.height : Self.linkInset,
                               width: min(size.width, bounds.width * 0.6), height: size.height)
        let toRight = leftFrame.insetBy(dx: -12, dy: -12).contains(mouse)
        if toRight != linkTrailing.isActive {
            NSLayoutConstraint.deactivate([toRight ? linkLeading : linkTrailing])
            NSLayoutConstraint.activate([toRight ? linkTrailing : linkLeading])
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - 確認

    /// 待っている確認の数（出しているものは含まない。テスト用）
    var queuedPromptCount: Int { queue.count }

    /// 確認を出して答えを待つ。1 つのタブで同時に出す確認は 1 つまでとし、残りは順に出す
    func ask(_ spec: PromptView.Spec) async -> PromptView.Answer {
        await withCheckedContinuation { continuation in
            queue.append((spec, continuation))
            showNextPrompt()
        }
    }

    private func showNextPrompt() {
        guard current == nil, !queue.isEmpty else { return }
        let (spec, continuation) = queue.removeFirst()
        let prompt = PromptView(spec: spec) { [weak self] answer in
            continuation.resume(returning: answer)
            self?.current = nil
            self?.showNextPrompt()
        }
        current = prompt
        prompt.translatesAutoresizingMaskIntoConstraints = false
        addSubview(prompt)
        NSLayoutConstraint.activate([
            prompt.centerXAnchor.constraint(equalTo: centerXAnchor),
            prompt.topAnchor.constraint(equalTo: topAnchor, constant: 12),
        ])
    }

    /// 一番上の枠が新しいページで確定した：前のページの依頼の確認を、答えずに取り下げる（残すのはアプリからの問いだけ）
    func dismissPromptsForNavigation() {
        let (keep, drop) = (queue.filter { $0.0.keepsAcrossNavigation }, queue.filter { !$0.0.keepsAcrossNavigation })
        queue = keep
        drop.forEach { $0.1.resume(returning: PromptView.Answer(button: nil, values: [])) }
        if let current, !current.spec.keepsAcrossNavigation { current.dismiss() }
        passwordMenu?.dismiss()
    }

    /// 出している確認と待っている確認を、すべて答えずに取り下げる
    func dismissPrompts() {
        let waiting = queue
        queue.removeAll()
        waiting.forEach { $0.1.resume(returning: PromptView.Answer(button: nil, values: [])) }
        current?.dismiss()
        passwordMenu?.dismiss()
    }

    // MARK: - 読み込みの失敗

    /// 理由と「再読み込み」を出す。証明書のエラーを回避して開く手段は設けない（N-11）
    func showError(_ message: String, retry: @escaping () -> Void) {
        hideError()
        let view = ErrorView(message: message, retry: retry)
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view, positioned: .above, relativeTo: webView)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: leadingAnchor),
            view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor),
            view.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        errorView = view
    }

    var isShowingError: Bool { errorView != nil }

    func hideError() {
        errorView?.removeFromSuperview()
        errorView = nil
    }
}

/// 読み込みの失敗の表示
@MainActor
private final class ErrorView: NSView {
    private let retry: () -> Void

    init(message: String, retry: @escaping () -> Void) {
        self.retry = retry
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.textBackgroundColor.cgColor

        let icon = NSImageView(image: NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 34, weight: .light)
        icon.contentTintColor = .tertiaryLabelColor
        let title = NSTextField(labelWithString: String(localized: "ページを開けませんでした"))
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        let detail = NSTextField(wrappingLabelWithString: message)
        detail.font = .systemFont(ofSize: 13)
        detail.preferredMaxLayoutWidth = 400
        detail.alignment = .center
        detail.textColor = .secondaryLabelColor
        let button = NSButton(title: String(localized: "再読み込み"), target: self, action: #selector(reload))
        button.controlSize = .large
        let stack = NSStackView(views: [icon, title, detail, button])
        stack.orientation = .vertical
        stack.spacing = 8
        stack.setCustomSpacing(14, after: icon)
        stack.setCustomSpacing(18, after: detail)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -30),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func reload() { retry() }
}
