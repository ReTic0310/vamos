import AppKit

/// コマンドバー（9.3）。ウィンドウ中央の上寄りに重ねて出す。Esc か外側のクリックで閉じる
@MainActor
final class CommandBarView: NSView, NSTextFieldDelegate {
    enum Mode {
        /// ⌘T。確定するまでタブは作らない
        case newTab
        /// ⌘L。今のタブで開く
        case currentTab(UUID)
    }

    private let browser: Browser
    private let favicons: FaviconStore
    private let mode: Mode
    private let suggester = SearchSuggestions()
    private let panel = NSVisualEffectView()
    private let field = NSTextField()
    private let icon = NSImageView()
    private let badge = NSTextField(labelWithString: "")
    private let engineLabel = NSTextField(labelWithString: "")
    private let list = NSStackView()
    private var rows: [Suggestion] = []
    private var selected = 0
    private var site: SiteSearch?
    private var fetched: [String] = []
    private var actions: [CommandBarModel.Action] = []
    private var menuItems: [String: NSMenuItem] = [:]
    var onClose: (() -> Void)?

    private static let width: CGFloat = 660
    private static let rowHeight: CGFloat = 40

    init(browser: Browser, favicons: FaviconStore, mode: Mode) {
        self.browser = browser
        self.favicons = favicons
        self.mode = mode
        super.init(frame: .zero)
        collectActions()
        build()
        update()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - 組み立て

    private func build() {
        panel.material = .popover
        panel.blendingMode = .withinWindow
        panel.state = .active
        panel.wantsLayer = true
        panel.layer?.cornerRadius = 14
        panel.layer?.cornerCurve = .continuous
        panel.translatesAutoresizingMaskIntoConstraints = false
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
        shadow.shadowBlurRadius = 24
        shadow.shadowOffset = NSSize(width: 0, height: -8)
        panel.shadow = shadow

        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 19)
        field.placeholderString = "検索するか URL を入力"
        field.delegate = self
        field.cell?.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true

        icon.contentTintColor = .secondaryLabelColor
        icon.imageScaling = .scaleProportionallyDown

        badge.font = .systemFont(ofSize: 12, weight: .semibold)
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 5
        badge.isHidden = true

        // 入力欄の右に、既定の検索エンジンの名前を出す
        engineLabel.stringValue = browser.state.settings.searchEngine.name
        engineLabel.textColor = .tertiaryLabelColor
        engineLabel.setContentHuggingPriority(.required, for: .horizontal)

        list.orientation = .vertical
        list.spacing = 0
        list.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 8, right: 8)

        // 隠した印は詰めて並べる
        let top = NSStackView(views: [icon, badge, field, engineLabel])
        top.spacing = 10
        top.translatesAutoresizingMaskIntoConstraints = false
        list.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(top)
        panel.addSubview(list)
        addSubview(panel)
        NSLayoutConstraint.activate([
            panel.centerXAnchor.constraint(equalTo: centerXAnchor),
            panel.topAnchor.constraint(equalTo: topAnchor, constant: 110),
            panel.widthAnchor.constraint(equalToConstant: Self.width),
            top.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 18),
            top.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -18),
            top.centerYAnchor.constraint(equalTo: panel.topAnchor, constant: 28),
            icon.widthAnchor.constraint(equalToConstant: 18),
            icon.heightAnchor.constraint(equalToConstant: 18),
            list.topAnchor.constraint(equalTo: panel.topAnchor, constant: 56),
            list.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            list.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
            list.bottomAnchor.constraint(equalTo: panel.bottomAnchor),
        ])

        if case .currentTab(let id) = mode, let url = browser.state.tab(id)?.url {
            field.stringValue = url.absoluteString
        }
    }

    /// メインメニューの項目から操作の一覧を作る。定義はメニューだけに置く（6.5）
    private func collectActions() {
        let skip: Set<String> = ["undo:", "redo:", "cut:", "copy:", "paste:", "selectAll:", "orderFrontStandardAboutPanel:",
                                 "hide:", "hideOtherApplications:", "unhideAllApplications:", "arrangeInFront:", "performZoom:",
                                 "selectTabAtIndex:", "selectSpaceAtIndex:", "newTab:", "editURL:"]
        func walk(_ menu: NSMenu) {
            menu.update()
            for item in menu.items {
                if let submenu = item.submenu, submenu != NSApp.servicesMenu { walk(submenu); continue }
                guard let action = item.action, !item.isSeparatorItem, item.isEnabled, !skip.contains(NSStringFromSelector(action)) else { continue }
                let id = "\(NSStringFromSelector(action))#\(item.title)"
                menuItems[id] = item
                actions.append(.init(id: id, title: item.title.replacingOccurrences(of: "…", with: "")))
            }
        }
        if let menu = NSApp.mainMenu { walk(menu) }
        // Space「（名前）」へ切り替え
        for space in browser.state.spaces where space.id != browser.state.activeSpaceID {
            actions.append(.init(id: "space#\(space.id.uuidString)", title: "Space「\(space.name)」へ切り替え"))
        }
    }

    // MARK: - 表示

    /// 開いたらすぐ入力できるようにする（N-02）。⌘L は URL を全選択した状態で開く
    func focus() {
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    private var input: String { field.stringValue }

    private func update() {
        if let site {
            rows = CommandBarModel.siteSuggestions(site, input, suggestions: fetched)
        } else {
            let context = CommandBarModel.Context(state: browser.state, spaceID: browser.state.activeSpaceID, selectedTabID: browser.selectedTabID, actions: actions, suggestions: fetched)
            if case .currentTab = mode, input == browser.selectedTab?.url.absoluteString {
                rows = []
            } else {
                rows = CommandBarModel.suggestions(for: input, context)
            }
        }
        selected = min(selected, max(0, rows.count - 1))
        renderRows()
    }

    private func renderRows() {
        list.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let words = input.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        for (i, row) in rows.enumerated() {
            let view = RowView(row, image: image(for: row), highlight: words.first, selected: i == selected)
            view.onClick = { [weak self] in self?.execute(i) }
            view.heightAnchor.constraint(equalToConstant: Self.rowHeight).isActive = true
            list.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: list.widthAnchor, constant: -16).isActive = true
        }
        list.edgeInsets.bottom = rows.isEmpty ? 0 : 8
        // 入力欄の左のアイコン：空のときと検索の行では虫眼鏡、それ以外では選択中の候補のファビコン
        let current = rows.indices.contains(selected) ? rows[selected] : nil
        if input.isEmpty || current == nil || current!.isSearchLike || site != nil {
            icon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        } else {
            icon.image = image(for: current!)
        }
        badge.isHidden = site == nil
        badge.stringValue = site.map { " \($0.name) " } ?? ""
        badge.layer?.backgroundColor = Theme.fill(.selected, effectiveAppearance).cgColor
        engineLabel.isHidden = site != nil
        panel.layoutSubtreeIfNeeded()
    }

    private func image(for row: Suggestion) -> NSImage? {
        switch row.kind {
        case .search, .suggestion, .siteSearch: return NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        case .action: return NSImage(systemSymbolName: "command", accessibilityDescription: nil)
        default: return favicons.image(for: row.url) ?? NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
        }
    }

    // MARK: - 入力

    private var isComposing: Bool {
        (field.currentEditor() as? NSTextView)?.hasMarkedText() ?? false
    }

    func controlTextDidChange(_ obj: Notification) {
        // 変換中は候補を更新しない
        guard !isComposing else { return }
        selected = 0
        fetched = []
        update()
        guard browser.state.settings.suggestions else { return }
        suggester.fetch(input, engine: browser.state.settings.searchEngine) { [weak self] words in
            guard let self, !self.isComposing else { return }
            self.fetched = words
            self.update()
        }
    }

    // 変換中の Enter・Tab・Esc・↑↓ は入力メソッドが受け取るので、ここには確定後のものだけが届く
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            execute(selected)
        case #selector(NSResponder.cancelOperation(_:)):
            if site != nil { exitSite() } else { close() }
        case #selector(NSResponder.moveDown(_:)):
            move(1)
        case #selector(NSResponder.moveUp(_:)):
            move(-1)
        case #selector(NSResponder.insertTab(_:)):
            // 「○○ で検索」があれば、そのサイトの中を検索するモードに入る
            guard site == nil, let row = rows.first(where: { if case .enterSite = $0.kind { true } else { false } }),
                  case .enterSite(let target) = row.kind else { return true }
            enterSite(target)
        case #selector(NSResponder.deleteBackward(_:)) where site != nil && input.isEmpty:
            exitSite()
        default:
            return false
        }
        return true
    }

    private func move(_ offset: Int) {
        guard !rows.isEmpty else { return }
        selected = (selected + offset + rows.count) % rows.count
        renderRows()
    }

    private func enterSite(_ target: SiteSearch) {
        site = target
        field.stringValue = ""
        fetched = []
        selected = 0
        update()
    }

    private func exitSite() {
        site = nil
        fetched = []
        update()
    }

    /// 外側のクリックで閉じる
    override func mouseDown(with event: NSEvent) {
        if !panel.frame.contains(convert(event.locationInWindow, from: nil)) { close() }
    }

    func close() {
        suggester.cancel()
        removeFromSuperview()
        onClose?()
    }

    // MARK: - 実行

    private func execute(_ index: Int) {
        let engine = browser.state.settings.searchEngine
        guard rows.indices.contains(index) else {
            // 候補がない（⌘L で URL を変えずに Enter など）
            if let url = CommandInput.url(for: input, engine: engine) { open(url) } else { close() }
            return
        }
        let row = rows[index]
        switch row.kind {
        case .open(let url): open(url)
        case .search(let query), .suggestion(let query): engine.searchURL(for: query).map(open)
        case .siteSearch(let site, let query): site.url(for: query).map(open)
        case .enterSite(let target): enterSite(target)
        case .switchTab(let id), .showItem(let id):
            close()
            browser.selectTab(id)
        case .action(let id):
            close()
            if id.hasPrefix("space#"), let spaceID = UUID(uuidString: String(id.dropFirst(6))) {
                browser.switchSpace(spaceID)
            } else if let item = menuItems[id], let action = item.action {
                NSApp.sendAction(action, to: item.target, from: item)
            }
        }
    }

    private func open(_ url: URL) {
        close()
        switch mode {
        case .newTab: browser.openTab(url: url, origin: .user, select: true)
        case .currentTab(let id): browser.load(url, inTab: id)
        }
    }
}

/// 候補の 1 行
@MainActor
private final class RowView: NSView {
    var onClick: (() -> Void)?
    private let selected: Bool

    init(_ row: Suggestion, image: NSImage?, highlight: String?, selected: Bool) {
        self.selected = selected
        super.init(frame: .zero)
        let icon = NSImageView(image: image ?? NSImage())
        icon.contentTintColor = .secondaryLabelColor
        icon.imageScaling = .scaleProportionallyDown
        let title = NSTextField(labelWithAttributedString: Self.title(row, highlight: highlight))
        title.lineBreakMode = .byTruncatingTail
        title.maximumNumberOfLines = 1
        title.cell?.wraps = false
        title.cell?.truncatesLastVisibleLine = true
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        var views: [NSView] = [icon, title]
        if row.isOpenTab {
            // 開いているタブの行には、右に「タブに切り替え」と矢印を出す
            let hint = NSTextField(labelWithString: "タブに切り替え →")
            hint.textColor = .secondaryLabelColor
            hint.font = .systemFont(ofSize: 12)
            hint.setContentHuggingPriority(.required, for: .horizontal)
            views.append(NSView())
            views.append(hint)
        }
        let stack = NSStackView(views: views)
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// 「題名 — 短くした URL」。入力の最初の語に一致する部分を太字にする
    private static func title(_ row: Suggestion, highlight: String?) -> NSAttributedString {
        let text = NSMutableAttributedString(string: row.title, attributes: [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.labelColor])
        if let highlight, let range = row.title.lowercased().range(of: highlight) {
            let start = row.title.distance(from: row.title.startIndex, to: range.lowerBound)
            text.addAttribute(.font, value: NSFont.systemFont(ofSize: 14, weight: .semibold), range: NSRange(location: start, length: highlight.count))
        }
        if let detail = row.detail, !detail.isEmpty {
            let separator = row.isSearchLike ? "  " : " — "
            text.append(NSAttributedString(string: separator + detail, attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.secondaryLabelColor]))
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        text.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: text.length))
        return text
    }

    override func draw(_ dirtyRect: NSRect) {
        guard selected else { return }
        Theme.fill(.selected, effectiveAppearance).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: Theme.cornerRadius, yRadius: Theme.cornerRadius).fill()
    }

    override func mouseUp(with event: NSEvent) { onClick?() }
}
