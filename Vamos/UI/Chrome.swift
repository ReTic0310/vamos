import AppKit

/// ウィンドウの地。外観（ライト／ダーク）が変わったら描き直す
@MainActor
final class RootView: NSView {
    var onAppearanceChange: (() -> Void)?
    override var mouseDownCanMoveWindow: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }
}

/// サイドバーが隠れているとき、ポインタを左端へ寄せたことを知らせる
@MainActor
final class EdgeView: NSView {
    var onEnter: (() -> Void)?
    private var area: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        self.area = area
    }

    override func mouseEntered(with event: NSEvent) { onEnter?() }
    /// クリックは下（サイドバーや Web 表示）へ素通りさせる
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 追跡範囲の出入りを、クロージャで知らせる（ビューの持ち主が複数の範囲を見分けるため）
@MainActor
final class HoverWatcher: NSResponder {
    var onEnter: (() -> Void)?
    var onExit: (() -> Void)?
    private var area: NSTrackingArea?

    /// `view` 全体を見張る（大きさが変わっても追う）
    func watch(_ view: NSView) {
        if let area { view.removeTrackingArea(area) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        view.addTrackingArea(area)
        self.area = area
    }

    override func mouseEntered(with event: NSEvent) { onEnter?() }
    override func mouseExited(with event: NSEvent) { onExit?() }
}

/// Web 表示の上に浮かせる板（ページ内検索、確認、知らせ）。今の Space の色の無地に、細い縁と影。
/// ウィンドウに入るたびに色を当て直す（Space を切り替えて戻ったときなど）
@MainActor
class CardView: NSView {
    /// 角丸。`pill` なら高さの半分
    var radius: CGFloat = 12
    var pill = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.2)
        shadow.shadowBlurRadius = 16
        shadow.shadowOffset = NSSize(width: 0, height: -6)
        self.shadow = shadow
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { renderCard() }
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = pill ? bounds.height / 2 : radius
    }

    /// 今の Space の色を当てる
    func renderCard() {
        let colors = Theme.colors
        appearance = colors.appearance
        layer?.backgroundColor = colors.surface.cgColor
        layer?.cornerRadius = pill ? bounds.height / 2 : radius
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
        layer?.borderColor = colors.fg.withAlphaComponent(0.12).cgColor
    }
}

/// Web 表示の上端に短く重ねる知らせ（10.2）
@MainActor
final class Toast: CardView {
    private let label = NSTextField(labelWithString: "")
    private var hideTask: Task<Void, Never>?

    override init(frame: NSRect) {
        super.init(frame: frame)
        pill = true
        alphaValue = 0
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ text: NSAttributedString, for seconds: Double) {
        renderCard()
        label.attributedStringValue = text
        hideTask?.cancel()
        Theme.animate(Theme.quick) { self.animator().alphaValue = 1 }
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, !Task.isCancelled else { return }
            Theme.animate(Theme.slide) { self.animator().alphaValue = 0 }
        }
    }
}

/// ページの全画面は WebKit が別の窓で出すので、知らせは画面の上端に浮かぶ小窓で出す（10.2）
@MainActor
enum FullscreenNotice {
    private static var panel: NSPanel?
    private static var hideTask: Task<Void, Never>?

    static func show(_ message: String, for seconds: Double) {
        let label = NSTextField(labelWithString: message)
        label.font = .systemFont(ofSize: Theme.textSize, weight: .medium)
        label.textColor = .white
        let size = label.fittingSize
        let frame = NSRect(x: 0, y: 0, width: size.width + 28, height: size.height + 14)
        let panel = self.panel ?? {
            let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
            panel.level = .screenSaver
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.ignoresMouseEvents = true
            panel.hasShadow = false
            return panel
        }()
        let background = NSView(frame: frame)
        background.wantsLayer = true
        background.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.75).cgColor
        background.layer?.cornerRadius = 8
        label.frame = NSRect(x: 14, y: 7, width: size.width, height: size.height)
        background.addSubview(label)
        panel.contentView = background
        if let screen = NSScreen.main {
            panel.setFrame(NSRect(x: screen.frame.midX - frame.width / 2, y: screen.frame.maxY - frame.height - 24, width: frame.width, height: frame.height), display: true)
        }
        panel.orderFrontRegardless()
        self.panel = panel
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            panel.orderOut(nil)
        }
    }
}

/// 吹き出し（Space の編集、ダウンロードの一覧）。Arc のように、透ける素材ではなく今の Space の色の無地にする。
/// 中身は矢印を避けた範囲（safe area）に置き、地は矢印まで塗る
@MainActor
enum SolidPopover {
    static func make(_ content: NSViewController, behavior: NSPopover.Behavior) -> NSPopover {
        let popover = NSPopover()
        popover.behavior = behavior
        popover.hasFullSizeContent = true
        popover.appearance = Theme.colors.appearance
        popover.contentViewController = Host(content)
        return popover
    }

    private final class Host: NSViewController {
        private let content: NSViewController

        init(_ content: NSViewController) {
            self.content = content
            super.init(nibName: nil, bundle: nil)
            addChild(content)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func loadView() {
            let root = NSView()
            root.wantsLayer = true
            root.layer?.backgroundColor = Theme.colors.surface.cgColor
            let inner = content.view
            inner.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(inner)
            let safe = root.safeAreaLayoutGuide
            NSLayoutConstraint.activate([
                inner.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
                inner.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
                inner.topAnchor.constraint(equalTo: safe.topAnchor),
                inner.bottomAnchor.constraint(equalTo: safe.bottomAnchor),
            ])
            view = root
        }
    }
}
