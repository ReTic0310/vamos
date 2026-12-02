import AppKit

/// コマンドバー（9.3）。今は最小限：URL の入力と検索だけ。
/// TODO(F-04)：候補の行、検索候補、サイト内検索、タブの切り替え、操作の実行、インライン補完
@MainActor
final class CommandBarView: NSView, NSTextFieldDelegate {
    enum Mode {
        /// ⌘T。確定するまでタブは作らない
        case newTab
        /// ⌘L。今のタブで開く
        case currentTab(UUID)
    }

    private let browser: Browser
    private let mode: Mode
    private let field = NSTextField()
    private let panel = NSVisualEffectView()
    var onClose: (() -> Void)?

    init(browser: Browser, mode: Mode) {
        self.browser = browser
        self.mode = mode
        super.init(frame: .zero)
        build()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        panel.material = .popover
        panel.blendingMode = .withinWindow
        panel.state = .active
        panel.wantsLayer = true
        panel.layer?.cornerRadius = 14
        panel.layer?.cornerCurve = .continuous
        panel.translatesAutoresizingMaskIntoConstraints = false

        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 20)
        field.placeholderString = "検索するか URL を入力"
        field.delegate = self
        field.cell?.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.translatesAutoresizingMaskIntoConstraints = false

        // 入力欄の右に、既定の検索エンジンの名前を出す
        let engine = NSTextField(labelWithString: browser.state.settings.searchEngine.name)
        engine.textColor = .tertiaryLabelColor
        engine.translatesAutoresizingMaskIntoConstraints = false
        engine.setContentHuggingPriority(.required, for: .horizontal)

        addSubview(panel)
        panel.addSubview(field)
        panel.addSubview(engine)
        NSLayoutConstraint.activate([
            panel.centerXAnchor.constraint(equalTo: centerXAnchor),
            panel.topAnchor.constraint(equalTo: topAnchor, constant: 120),
            panel.widthAnchor.constraint(equalToConstant: 640),
            panel.heightAnchor.constraint(equalToConstant: 56),
            field.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 18),
            field.centerYAnchor.constraint(equalTo: panel.centerYAnchor),
            engine.leadingAnchor.constraint(equalTo: field.trailingAnchor, constant: 8),
            engine.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -18),
            engine.centerYAnchor.constraint(equalTo: panel.centerYAnchor),
        ])

        if case .currentTab(let id) = mode, let url = browser.state.tab(id)?.url {
            field.stringValue = url.absoluteString
        }
    }

    /// 開いたらすぐ入力できるようにする（N-02）。⌘L は URL を全選択した状態で開く
    func focus() {
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    /// 外側のクリックで閉じる
    override func mouseDown(with event: NSEvent) {
        if !panel.frame.contains(convert(event.locationInWindow, from: nil)) { close() }
    }

    func close() {
        removeFromSuperview()
        onClose?()
    }

    // 変換中の Enter・Esc は入力メソッドが受け取るので、ここには確定後のものだけが届く
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            submit()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            close()
            return true
        default:
            return false
        }
    }

    private func submit() {
        guard let url = CommandInput.url(for: field.stringValue, engine: browser.state.settings.searchEngine) else { return }
        close()
        switch mode {
        case .newTab: browser.openTab(url: url, origin: .user, select: true)
        case .currentTab(let id): browser.load(url, inTab: id)
        }
    }
}
