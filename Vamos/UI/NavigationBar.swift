import AppKit

/// 戻る・進む・再読み込みが使えるか
struct NavigationState: Equatable {
    var canGoBack = false
    var canGoForward = false
    var isLoading = false
    var hasPage = false
}

/// 戻る・進む・再読み込み（読み込み中は中止）のボタンの組
@MainActor
final class NavigationButtons: NSStackView {
    let back: IconButton
    let forward: IconButton
    let reload: IconButton
    var onBack: (() -> Void)?
    var onForward: (() -> Void)?
    var onReload: (() -> Void)?
    var onStop: (() -> Void)?
    private var isLoading = false

    /// `compact`：URL バー用の小さなボタン
    init(compact: Bool = false) {
        let size: CGFloat = compact ? 24 : 28
        back = IconButton("arrow.left", String(localized: "戻る（⌘[）"), size: size)
        forward = IconButton("arrow.right", String(localized: "進む（⌘]）"), size: size)
        reload = IconButton("arrow.clockwise", String(localized: "再読み込み（⌘R）"), size: size)
        super.init(frame: .zero)
        if compact { for button in [back, forward, reload] { button.symbolSize = 12.5 } }
        orientation = .horizontal
        spacing = 2
        translatesAutoresizingMaskIntoConstraints = false
        for button in [back, forward, reload] { addArrangedSubview(button) }
        back.onClick = { [weak self] in self?.onBack?() }
        forward.onClick = { [weak self] in self?.onForward?() }
        reload.onClick = { [weak self] in
            guard let self else { return }
            if self.isLoading { self.onStop?() } else { self.onReload?() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(_ state: NavigationState) {
        back.isEnabled = state.canGoBack
        forward.isEnabled = state.canGoForward
        reload.isEnabled = state.hasPage
        isLoading = state.isLoading
        reload.symbol = state.isLoading ? "xmark" : "arrow.clockwise"
        reload.toolTip = state.isLoading ? String(localized: "読み込みを中止（⌘.）") : String(localized: "再読み込み（⌘R）")
    }

    func redraw() {
        for button in [back, forward, reload] { button.needsDisplay = true }
    }
}

/// サイドバーの最上段（Arc と同じ）：信号機のボタン（ふだんは畳む）、サイドバーの切り替え、戻る・進む・再読み込み。
/// 空いている所をつかむとウィンドウを動かせる
@MainActor
final class SidebarHeader: NSView {
    let controls = WindowControls()
    let toggle = IconButton("sidebar.left", String(localized: "サイドバーを隠す（⌘S）"))
    let navigation = NavigationButtons()
    private let leftGroup = NSStackView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        leftGroup.orientation = .horizontal
        leftGroup.spacing = 4
        leftGroup.translatesAutoresizingMaskIntoConstraints = false
        leftGroup.addArrangedSubview(controls)
        leftGroup.addArrangedSubview(toggle)
        addSubview(leftGroup)
        addSubview(navigation)
        controls.attach(to: self, group: leftGroup)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Theme.headerHeight),
            // 信号機を畳んでいるときは、切り替えのボタンが左へ詰まる
            leftGroup.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            leftGroup.centerYAnchor.constraint(equalTo: centerYAnchor),
            navigation.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Theme.sidebarInset),
            navigation.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { true }

    func redraw() {
        toggle.needsDisplay = true
        controls.needsDisplay = true
        navigation.redraw()
    }
}

/// 信号機のボタン（閉じる・しまう・フルスクリーン）を自前で描く。macOS のものは使わない（隠すと場所が残り、ホバーで記号が出るため）。
/// ふだんは幅 0 に畳み、親の左端の細い帯にポインタを寄せると広げる。離れたらすぐ畳む。記号は出さない
@MainActor
final class WindowControls: NSView {
    private static let diameter: CGFloat = 12
    private static let gap: CGFloat = 8
    private static let expandedWidth: CGFloat = diameter * 3 + gap * 2 + 6
    private var width: NSLayoutConstraint!
    private(set) var isExpanded = false
    private var pressed: Int?

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        isHidden = true
        width = widthAnchor.constraint(equalToConstant: Self.expandedWidth)
        NSLayoutConstraint.activate([width, heightAnchor.constraint(equalToConstant: Self.diameter + 8)])
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    /// 左端の帯（幅 16pt、親の高さいっぱい）。ここにポインタを寄せると広げる
    private let zone = HotZone()
    private var ownArea: NSTrackingArea?

    /// 見張る相手（サイドバーの最上段や URL バー）の左端に帯を置く
    func attach(to host: NSView, group: NSView) {
        zone.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(zone)
        NSLayoutConstraint.activate([
            zone.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            zone.topAnchor.constraint(equalTo: host.topAnchor),
            zone.bottomAnchor.constraint(equalTo: host.bottomAnchor),
            zone.widthAnchor.constraint(equalToConstant: 16),
        ])
        zone.onChange = { [weak self] in self?.pointerMoved() }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let ownArea { removeTrackingArea(ownArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        ownArea = area
    }

    override func mouseEntered(with event: NSEvent) { pointerMoved() }
    override func mouseExited(with event: NSEvent) { pointerMoved() }

    /// 帯かボタンの上にあれば広げ、どちらにもなければすぐ畳む
    private func pointerMoved() {
        guard let window, window.isVisible, !zone.isHiddenOrHasHiddenAncestor else { return setExpanded(false) }
        let mouse = window.mouseLocationOutsideOfEventStream
        let inZone = zone.bounds.contains(zone.convert(mouse, from: nil))
        let inControls = !isHidden && bounds.insetBy(dx: -2, dy: -6).contains(convert(mouse, from: nil))
        setExpanded(inZone || inControls)
    }

    /// 広げている間だけ、ポインタの位置を見て離れたら畳む（隠れる・動くときは離れた知らせが来ないため）。止まっている間は休む
    private lazy var watch = PointerWatch(interval: 0.25) { [weak self] in self?.pointerMoved() }

    func setExpanded(_ expanded: Bool) {
        guard expanded != isExpanded else { return }
        isExpanded = expanded
        if expanded { watch.start() } else { watch.stop() }
        Theme.animate(0.14) { [self] in
            isHidden = !expanded
            superview?.layoutSubtreeIfNeeded()
        }
    }

    private func rect(_ index: Int) -> NSRect {
        let d = Self.diameter
        return NSRect(x: 6 + CGFloat(index) * (d + Self.gap), y: (bounds.height - d) / 2, width: d, height: d)
    }

    override func draw(_ dirtyRect: NSRect) {
        let active = window?.isKeyWindow ?? true
        let colors: [NSColor] = active
            ? [NSColor(hex: "#ff5f57")!, NSColor(hex: "#febc2e")!, NSColor(hex: "#28c840")!]
            : Array(repeating: themeColors.fg.withAlphaComponent(0.22), count: 3)
        for (i, color) in colors.enumerated() {
            (pressed == i ? color.blended(withFraction: 0.25, of: .black) ?? color : color).setFill()
            NSBezierPath(ovalIn: rect(i)).fill()
        }
    }

    private func index(at event: NSEvent) -> Int? {
        let point = convert(event.locationInWindow, from: nil)
        return (0..<3).first { rect($0).insetBy(dx: -3, dy: -4).contains(point) }
    }

    override func mouseDown(with event: NSEvent) {
        pressed = index(at: event)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let hit = index(at: event)
        defer { pressed = nil; needsDisplay = true }
        guard let hit, hit == pressed, let window else { return }
        setExpanded(false)
        switch hit {
        case 0: window.performClose(nil)
        case 1: window.miniaturize(nil)
        default: window.toggleFullScreen(nil)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        guard let window else { return }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(keyChanged), name: name, object: window)
        }
    }

    @objc private func keyChanged() { needsDisplay = true }
}

/// URL バー（10.2）。2 つの出し方がある：
/// - hover：ふだんは隠し、ポインタを Web 表示の上端に寄せたときだけ、ページの上に浮かせて出す（Roa と同じ）
/// - toolbar：Web 表示の上の地に、薄いバーとして常に出す（Arc と同じ）
/// どちらも、真ん中に URL（登録可能なドメインを濃く）とリンクのコピー、サイドバーを隠しているときは左に操作のボタンを置く
@MainActor
final class URLBar: NSView {
    let controls = WindowControls()
    let toggle = IconButton("sidebar.left", String(localized: "サイドバーを出す（⌘S）"), size: 24)
    let navigation = NavigationButtons(compact: true)
    private let copy = IconButton("link", String(localized: "リンクをコピー（⌘⇧C）"), size: 22)
    /// 翻訳（日本語以外のページだけ出す。9.14）
    private let translate = IconButton("translate", String(localized: "日本語に翻訳"), size: 22)
    /// 拡大率（100% でないときだけ出す。押すと 100% に戻す。9.0）
    private let zoomBadge = ZoomBadge()
    /// 拡張機能（拡張機能の設計書 3.2・9.1）：固定したボタンと、右端のパズルのアイコン（押すと一覧）
    let extensionsButton = IconButton("puzzlepiece.extension", String(localized: "拡張機能"), size: 22)
    private let pinnedExtensions = NSStackView()
    var onExtensionsMenu: ((NSView) -> Void)?
    var onExtensionAction: ((UUID, NSView) -> Void)?
    var extensionMenu: ((UUID) -> NSMenu?)?
    private let right = NSStackView()
    private let urlField = URLLabel()
    private let left = NSStackView()
    private let center = NSStackView()
    private var leftLeading: NSLayoutConstraint!
    private(set) var mode: URLBarMode = .hover

    var onEditURL: (() -> Void)? {
        get { urlField.onClick }
        set { urlField.onClick = newValue }
    }
    var onCopy: (() -> Void)?
    var onTranslate: (() -> Void)?
    var onResetZoom: (() -> Void)? {
        get { zoomBadge.onClick }
        set { zoomBadge.onClick = newValue }
    }

    /// 拡大率の札。1 なら隠す
    func showZoom(_ value: Double) {
        zoomBadge.isHidden = SiteZoom.isDefault(value)
        zoomBadge.text = SiteZoom.percent(value)
    }

    /// 右の列の並び（試験用）
    var trailingItems: [NSView] { right.arrangedSubviews }
    var translateButton: NSView { translate }
    var zoomBadgeView: NSView { zoomBadge }

    /// 拡張機能の並び。`hasAny` が偽ならパズルのアイコンも隠す
    func showExtensions(pinned: [ExtensionItem], hasAny: Bool) {
        extensionsButton.isHidden = !hasAny
        pinnedExtensions.isHidden = pinned.isEmpty
        let current = pinnedExtensions.arrangedSubviews.compactMap { $0 as? ExtensionIconButton }
        if current.map(\.itemID) == pinned.map(\.id) {
            for (button, item) in zip(current, pinned) { button.update(item) }
            return
        }
        current.forEach { $0.removeFromSuperview() }
        for item in pinned {
            let button = ExtensionIconButton(item)
            button.onClick = { [weak self] button in self?.onExtensionAction?(button.itemID, button) }
            button.menuProvider = { [weak self, id = item.id] in self?.extensionMenu?(id) }
            pinnedExtensions.addArrangedSubview(button)
        }
    }

    /// 翻訳のボタン。訳している間は押すと原文に戻す
    func showTranslate(_ visible: Bool, translated: Bool) {
        translate.isHidden = !visible
        translate.toolTip = translated ? String(localized: "原文に戻す") : String(localized: "日本語に翻訳")
        translate.restingAlpha = translated ? 1 : 0.75
        translate.needsDisplay = true
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        left.orientation = .horizontal
        left.spacing = 2
        left.translatesAutoresizingMaskIntoConstraints = false
        left.addArrangedSubview(controls)
        left.addArrangedSubview(toggle)
        left.addArrangedSubview(navigation)
        toggle.symbolSize = 12.5
        center.orientation = .horizontal
        center.spacing = 0
        center.translatesAutoresizingMaskIntoConstraints = false
        center.addArrangedSubview(copy)
        center.addArrangedSubview(urlField)
        translate.isHidden = true
        translate.symbolSize = 11.5
        translate.onClick = { [weak self] in self?.onTranslate?() }
        addSubview(left)
        addSubview(center)
        // 拡大率の札と翻訳のボタンはバーの右端（必要なときだけ出す）
        zoomBadge.isHidden = true
        right.orientation = .horizontal
        right.spacing = 2
        right.translatesAutoresizingMaskIntoConstraints = false
        right.addArrangedSubview(zoomBadge)
        right.addArrangedSubview(translate)
        pinnedExtensions.orientation = .horizontal
        pinnedExtensions.spacing = 1
        right.addArrangedSubview(pinnedExtensions)
        extensionsButton.symbolSize = 12
        extensionsButton.isHidden = true
        extensionsButton.onClick = { [weak self] in
            guard let self else { return }
            self.onExtensionsMenu?(self.extensionsButton)
        }
        right.addArrangedSubview(extensionsButton)
        // 固定したものがないときは隠す（空の列でも間隔が入り、翻訳・拡大率の位置が 5:17 以前とずれるため）
        pinnedExtensions.isHidden = true
        addSubview(right)
        controls.attach(to: self, group: left)
        leftLeading = left.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6)
        NSLayoutConstraint.activate([
            leftLeading,
            left.centerYAnchor.constraint(equalTo: centerYAnchor),
            center.centerXAnchor.constraint(equalTo: centerXAnchor).withPriority(.defaultHigh),
            center.centerYAnchor.constraint(equalTo: centerYAnchor),
            center.leadingAnchor.constraint(greaterThanOrEqualTo: left.trailingAnchor, constant: 8),
            center.trailingAnchor.constraint(lessThanOrEqualTo: right.leadingAnchor, constant: -4),
            right.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            right.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        copy.onClick = { [weak self] in self?.onCopy?() }
        copy.symbolSize = 11
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.22)
        shadow.shadowBlurRadius = 14
        shadow.shadowOffset = NSSize(width: 0, height: -6)
        self.shadow = shadow
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { mode == .toolbar }

    /// `showsControls`：サイドバーを隠しているとき、左にサイドバーと移動のボタンを出す。
    /// `leading`：toolbar で信号機を避けるための左の余白
    func configure(mode: URLBarMode, showsControls: Bool, leading: CGFloat) {
        self.mode = mode
        left.isHidden = !showsControls
        leftLeading.constant = leading
        render()
    }

    func show(_ url: URL?) {
        urlField.url = url
        copy.isEnabled = url != nil
    }

    func render() {
        let colors = themeColors
        appearance = colors.appearance
        switch mode {
        case .hover:
            // 地と同じ色の板を浮かせる
            layer?.backgroundColor = colors.solid.cgColor
            layer?.cornerRadius = 10
            layer?.cornerCurve = .continuous
            layer?.borderWidth = 0.5
            layer?.borderColor = colors.fg.withAlphaComponent(0.12).cgColor
            shadow?.shadowColor = NSColor.black.withAlphaComponent(0.22)
        case .toolbar:
            layer?.backgroundColor = nil
            layer?.cornerRadius = 0
            layer?.borderWidth = 0
            shadow?.shadowColor = .clear
        }
        urlField.needsDisplay = true
        toggle.needsDisplay = true
        copy.needsDisplay = true
        zoomBadge.needsDisplay = true
        extensionsButton.needsDisplay = true
        pinnedExtensions.arrangedSubviews.forEach { $0.needsDisplay = true }
        navigation.redraw()
    }
}

/// URL バーの拡大率の札（「125%」）。押すと 100% に戻す
@MainActor
final class ZoomBadge: NSView {
    var text = "" { didSet { if text != oldValue { invalidateIntrinsicContentSize(); needsDisplay = true } } }
    var onClick: (() -> Void)?
    private var hovering = false
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        toolTip = String(localized: "拡大率を 100% に戻す（⌘0）")
        setAccessibilityRole(.button)
        setAccessibilityLabel(String(localized: "拡大率を 100% に戻す"))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private var attributed: NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: Theme.colors.fg.withAlphaComponent(hovering ? 0.95 : 0.7),
        ])
    }

    override var intrinsicContentSize: NSSize {
        let size = attributed.size()
        return NSSize(width: ceil(size.width) + 14, height: 20)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
    override func accessibilityPerformPress() -> Bool { onClick?(); return true }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 2), xRadius: 6, yRadius: 6)
        Theme.colors.fg.withAlphaComponent(hovering ? 0.14 : 0.08).setFill()
        path.fill()
        let string = attributed
        let size = string.size()
        string.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2))
    }
}

/// URL の文字。押すとコマンドバーで URL を編集する（⌘L と同じ）
@MainActor
private final class URLLabel: HoverView {
    var onClick: (() -> Void)?
    var url: URL? { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        toolTip = String(localized: "URL を編集（⌘L）")
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.defaultHigh, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    private var text: NSAttributedString { URLText.compact(url, size: 12) }

    override var intrinsicContentSize: NSSize {
        NSSize(width: ceil(text.size().width) + 12, height: 22)
    }

    override func draw(_ dirtyRect: NSRect) {
        if isHovered {
            themeColors.hover.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: Theme.buttonRadius, yRadius: Theme.buttonRadius).fill()
        }
        // 幅に合わせてホストを左から省く（登録可能なドメインを必ず残す。N-04）
        let text = URLText.compact(url, size: 12, width: bounds.width - 12)
        let size = text.size()
        text.draw(with: NSRect(x: 6, y: (bounds.height - size.height) / 2, width: bounds.width - 12, height: size.height),
                  options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
}

/// URL の見せ方（10.2、N-04）。登録可能なドメインを濃く、その前のサブドメインとパスを薄く出す。
/// `https://` は省き、`http://` は警告の印をつけて残す。国際化ドメイン名は Punycode のまま。ポートは省かない
@MainActor
enum URLText {
    static func attributed(_ url: URL?, size: CGFloat) -> NSAttributedString {
        let colors = Theme.colors
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let base: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size), .foregroundColor: colors.fg2, .paragraphStyle: paragraph]
        guard let url, var host = url.host(percentEncoded: true), !host.isEmpty else {
            return NSAttributedString(string: url?.absoluteString ?? String(localized: "検索するか URL を入力"), attributes: base)
        }
        // IPv6 のアドレスは角かっこで囲む（ポートと区別するため）
        if host.contains(":") { host = "[\(host)]" }
        let text = NSMutableAttributedString()
        if url.scheme == "http" {
            let warning = NSTextAttachment()
            warning.image = Theme.symbol("exclamationmark.triangle.fill", size: size - 2, weight: .regular)?.tinted(.systemOrange)
            text.append(NSAttributedString(attachment: warning))
            text.append(NSAttributedString(string: " http://", attributes: base))
        } else if url.scheme != "https" {
            text.append(NSAttributedString(string: (url.scheme ?? "") + "://", attributes: base))
        }
        let registrable = PublicSuffixList.shared.registrableDomain(of: host) ?? host
        let prefix = host.hasSuffix(registrable) ? String(host.dropLast(registrable.count)) : ""
        text.append(NSAttributedString(string: prefix, attributes: base))
        var strong = base
        strong[.font] = NSFont.systemFont(ofSize: size, weight: .semibold)
        strong[.foregroundColor] = colors.fg
        text.append(NSAttributedString(string: registrable, attributes: strong))
        // ポートが違えば別のオリジンなので省かない（localhost:8765 など）
        if let port = url.port { text.append(NSAttributedString(string: ":\(port)", attributes: base)) }
        var rest = url.path(percentEncoded: false)
        if rest == "/" { rest = "" }
        if let query = url.query(percentEncoded: true) { rest += "?" + query }
        if !rest.isEmpty {
            var dim = base
            dim[.foregroundColor] = colors.fg3
            text.append(NSAttributedString(string: rest, attributes: dim))
        }
        return text
    }

    /// URL バー用（Arc と同じ）：ホスト名だけを 1 色で短く出す。先頭の `www.` は省く。
    /// サブドメインとポートは別のサイトを示すので残し、`http:` には警告の印を付ける（N-04）。全体は ⌘L やクリックで見られる。
    /// `width` を渡すと、収まらないホストは左から省く（Chrome の ElideHost と同じく、登録可能なドメインは必ず残す）。
    /// 渡さないときも、はみ出したら先頭から省く（末尾の登録可能なドメインとポートを残す）
    static func compact(_ url: URL?, size: CGFloat, width: CGFloat? = nil) -> NSAttributedString {
        let colors = Theme.colors
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingHead
        let base: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size, weight: .medium), .foregroundColor: colors.fg2, .paragraphStyle: paragraph]
        guard let url, var host = url.host(percentEncoded: true), !host.isEmpty else {
            let text = url.map { $0.scheme == "about" ? "" : $0.absoluteString } ?? String(localized: "検索するか URL を入力")
            return NSAttributedString(string: text.isEmpty ? String(localized: "検索するか URL を入力") : text, attributes: base)
        }
        if host.contains(":") { host = "[\(host)]" }
        if host.lowercased().hasPrefix("www."), host.count > 4 { host = String(host.dropFirst(4)) }
        let text = NSMutableAttributedString()
        if url.scheme == "http" {
            let warning = NSTextAttachment()
            warning.image = Theme.symbol("exclamationmark.triangle.fill", size: size - 2, weight: .regular)?.tinted(.systemOrange)
            text.append(NSAttributedString(attachment: warning))
            text.append(NSAttributedString(string: " ", attributes: base))
        } else if url.scheme != "https" {
            text.append(NSAttributedString(string: (url.scheme ?? "") + "://", attributes: base))
        }
        let port = url.port.map { NSAttributedString(string: ":\($0)", attributes: base) }
        if let width {
            let fixed = text.size().width + (port?.size().width ?? 0)
            host = elideHost(host, width: width - fixed, attributes: base)
        }
        text.append(NSAttributedString(string: host, attributes: base))
        if let port { text.append(port) }
        return text
    }

    /// ホストを左から省く（Chrome の url_formatter の ElideHost）。登録可能なドメイン（eTLD+1）は必ず残し、その前のサブドメインは
    /// 末尾から入るだけ残して、先頭に「…」を付ける。`width` に収まればそのまま。IP アドレスなど登録可能なドメインのないものは省かない
    static func elideHost(_ host: String, width: CGFloat, attributes: [NSAttributedString.Key: Any]) -> String {
        func measure(_ text: String) -> CGFloat { ceil(NSAttributedString(string: text, attributes: attributes).size().width) }
        guard measure(host) > width, let registrable = PublicSuffixList.shared.registrableDomain(of: host),
              host.count > registrable.count else { return host }
        let kept = String(host.suffix(registrable.count))
        let prefix = host.dropLast(registrable.count)
        // サブドメインの末尾から何文字残せるか
        var low = 0, high = prefix.count
        while low < high {
            let mid = (low + high + 1) / 2
            if measure("…" + prefix.suffix(mid) + kept) <= width { low = mid } else { high = mid - 1 }
        }
        return "…" + prefix.suffix(low) + kept
    }

}

extension NSLayoutConstraint {
    func withPriority(_ priority: NSLayoutConstraint.Priority) -> NSLayoutConstraint {
        self.priority = priority
        return self
    }
}

/// 透明な見張りの帯。クリックは下へ通す
@MainActor
private final class HotZone: NSView {
    var onChange: (() -> Void)?
    private var area: NSTrackingArea?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        self.area = area
    }

    override func mouseEntered(with event: NSEvent) { onChange?() }
    override func mouseExited(with event: NSEvent) { onChange?() }
}
