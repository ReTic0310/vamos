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

    private let browser: WindowBrowser
    private let favicons: FaviconStore
    private let mode: Mode
    private let suggester = SearchSuggestions()
    /// 影を落とす外枠と、すりガラスの中身
    private let panel = NSView()
    /// 板。透ける素材は WebKit の表示をぼかせず濁った灰色になるので、今の Space の色の無地にする
    private let glass = NSView()
    private let backdrop = NSView()
    private let line = NSView()
    private var panelTop: NSLayoutConstraint!
    private var panelCenter: NSLayoutConstraint!
    private var panelWidth: NSLayoutConstraint!
    /// サイドバーを固定しているとき、その幅（残りの真ん中に置く）
    var sidebarInset: CGFloat = 0 { didSet { needsLayout = true } }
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
    /// 今のプロファイルの履歴の索引（9.3）。ふだんは HistoryStore が持ち続けるもの。打つたびにメインで全件を探さない。
    /// 索引ができる前（起動の直後など）は履歴なしで出し、できたら出し直す
    private let search: HistorySearch
    /// 索引をこのコマンドバーが作った（閉じたら作るのをやめる）
    private let ownsSearch: Bool
    /// インライン補完で足した続き（選択状態）と、そのホスト名
    private var completionSuffix = ""
    private var completionHost: String?
    /// 削除の直後は補完しない
    private var suppressCompletion = false
    /// 最後の入力が削除だった（索引ができたときに補完しない）
    private var lastEditWasDeletion = false
    var onClose: (() -> Void)?
    /// URL を開いた（そのタブ）。履歴の重みに使う
    var onOpen: ((UUID) -> Void)?
    /// 検索候補を取りに送るか。プライベートウィンドウでは送らない（打った文字を外へ出さない。9.3、9.17）
    var fetchesSuggestions = true

    private static let maxWidth: CGFloat = 766
    private static let inputHeight: CGFloat = 58
    private static let rowHeight: CGFloat = 44

    /// - Parameters:
    ///   - history: 履歴の一覧（`search` がなければ、ここから裏で索引を作る）
    ///   - search: 今のプロファイルの履歴の索引（HistoryStore.search(profileID:)）
    init(browser: WindowBrowser, favicons: FaviconStore, history: [HistoryEntry] = [], search: HistorySearch? = nil, mode: Mode) {
        self.browser = browser
        self.favicons = favicons
        self.search = search ?? HistorySearch(entries: history)
        ownsSearch = search == nil
        self.mode = mode
        super.init(frame: .zero)
        collectActions()
        build()
        update()
        if !self.search.isReady {
            self.search.whenReady { [weak self] in self?.historyBecameReady() }
        }
    }

    /// 索引ができた：入力に合わせて補完と候補を出し直す
    private func historyBecameReady() {
        guard superview != nil, !isComposing else { return }
        if site == nil, completionSuffix.isEmpty, !lastEditWasDeletion { applyCompletion() }
        update()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - 組み立て

    private func build() {
        // 後ろのページを少しだけ暗くする
        backdrop.wantsLayer = true
        backdrop.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.1).cgColor
        backdrop.frame = bounds
        backdrop.autoresizingMask = [.width, .height]
        addSubview(backdrop)

        panel.wantsLayer = true
        panel.translatesAutoresizingMaskIntoConstraints = false
        panel.layer?.shadowColor = NSColor.black.cgColor
        panel.layer?.shadowOpacity = 0.32
        panel.layer?.shadowRadius = 40
        panel.layer?.shadowOffset = CGSize(width: 0, height: -24)
        glass.wantsLayer = true
        glass.layer?.cornerRadius = Theme.panelRadius
        glass.layer?.cornerCurve = .continuous
        glass.layer?.masksToBounds = true
        glass.layer?.borderWidth = 0.5
        glass.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(glass)

        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 17)
        field.placeholderString = String(localized: "検索するか URL を入力")
        field.setAccessibilityIdentifier("commandBar.field")
        field.delegate = self
        field.cell?.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true

        icon.contentTintColor = .secondaryLabelColor
        icon.imageScaling = .scaleProportionallyDown

        badge.font = .systemFont(ofSize: 12, weight: .semibold)
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 6
        badge.layer?.cornerCurve = .continuous
        badge.isHidden = true

        // 入力欄の右に、既定の検索エンジンの名前を出す
        engineLabel.stringValue = browser.state.settings.searchEngine.name
        engineLabel.font = .systemFont(ofSize: 11.5)
        engineLabel.textColor = .tertiaryLabelColor
        engineLabel.setContentHuggingPriority(.required, for: .horizontal)

        line.wantsLayer = true
        line.translatesAutoresizingMaskIntoConstraints = false

        list.orientation = .vertical
        list.spacing = 0
        list.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 8, right: 8)

        // 隠した印は詰めて並べる
        let top = NSStackView(views: [icon, badge, field, engineLabel])
        top.spacing = 12
        top.translatesAutoresizingMaskIntoConstraints = false
        list.translatesAutoresizingMaskIntoConstraints = false
        glass.addSubview(top)
        glass.addSubview(line)
        glass.addSubview(list)
        addSubview(panel)
        panelTop = panel.topAnchor.constraint(equalTo: topAnchor, constant: 110)
        panelCenter = panel.centerXAnchor.constraint(equalTo: centerXAnchor)
        panelWidth = panel.widthAnchor.constraint(equalToConstant: Self.maxWidth)
        NSLayoutConstraint.activate([
            panelCenter, panelTop, panelWidth,
            glass.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
            glass.topAnchor.constraint(equalTo: panel.topAnchor),
            glass.bottomAnchor.constraint(equalTo: panel.bottomAnchor),
            top.leadingAnchor.constraint(equalTo: glass.leadingAnchor, constant: 22),
            top.trailingAnchor.constraint(equalTo: glass.trailingAnchor, constant: -20),
            top.centerYAnchor.constraint(equalTo: glass.topAnchor, constant: Self.inputHeight / 2),
            icon.widthAnchor.constraint(equalToConstant: 18),
            icon.heightAnchor.constraint(equalToConstant: 18),
            line.topAnchor.constraint(equalTo: glass.topAnchor, constant: Self.inputHeight),
            line.leadingAnchor.constraint(equalTo: glass.leadingAnchor, constant: 12),
            line.trailingAnchor.constraint(equalTo: glass.trailingAnchor, constant: -12),
            line.heightAnchor.constraint(equalToConstant: 1),
            list.topAnchor.constraint(equalTo: line.bottomAnchor),
            list.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
            list.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
            list.bottomAnchor.constraint(equalTo: glass.bottomAnchor),
        ])

        if case .currentTab(let id) = mode, let url = browser.state.tab(id)?.url {
            field.stringValue = url.absoluteString
        }
    }

    /// 置く位置：候補が 5 つ出たときに、Web 表示の真ん中に来る位置で固定する（候補が減っても入力欄は動かない）
    override func layout() {
        let available = bounds.width - sidebarInset
        panelWidth.constant = min(Self.maxWidth, available - 32)
        panelCenter.constant = sidebarInset / 2
        let full = Self.inputHeight + 1 + 14 + Self.rowHeight * CGFloat(CommandBarModel.maxRows)
        panelTop.constant = max(16, (bounds.height - full) / 2)
        super.layout()
        panel.layer?.shadowPath = CGPath(roundedRect: panel.bounds, cornerWidth: Theme.panelRadius, cornerHeight: Theme.panelRadius, transform: nil)
    }

    /// 出すときは少し縮めた所から（Arc と同じ）
    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        guard superview != nil, !Theme.reduceMotion else { return }
        backdrop.alphaValue = 0
        panel.alphaValue = 0
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            backdrop.animator().alphaValue = 1
            panel.animator().alphaValue = 1
        }
        if let layer = panel.layer {
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 0.97
            scale.toValue = 1
            scale.duration = 0.2
            scale.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
            layer.add(scale, forKey: "in")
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
            actions.append(.init(id: "space#\(space.id.uuidString)", title: String(localized: "Space「\(space.name)」へ切り替え")))
        }
    }

    // MARK: - 表示

    /// 開いたらすぐ入力できるようにする（N-02）。⌘L は URL を全選択した状態で開く
    func focus() {
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    /// 利用者が打った文字（インライン補完で足した続きを除く）
    private var input: String {
        completionSuffix.isEmpty ? field.stringValue : String(field.stringValue.dropLast(completionSuffix.count))
    }

    private func update() {
        if let site {
            rows = CommandBarModel.siteSuggestions(site, input, suggestions: fetched)
        } else {
            var context = CommandBarModel.Context(state: browser.state, spaceID: browser.state.activeSpaceID, selectedTabID: browser.selectedTabID,
                                                  actions: actions, suggestions: fetched, inlineHost: completionHost)
            // 履歴は索引から引く（まだできていなければ履歴なし。できたら出し直す）
            let now = Date()
            let current = browser.selectedTab?.url.absoluteString
            context.now = now
            context.recentHistory = search.recent(limit: CommandBarModel.recentHistoryLimit, excluding: current) ?? []
            let words = input.trimmingCharacters(in: .whitespaces).lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
            context.historyMatches = words.isEmpty ? [] : search.matches(words, limit: CommandBarModel.historyLimit, now: now) ?? []
            if case .currentTab = mode, input == browser.selectedTab?.url.absoluteString {
                rows = CommandBarModel.currentTab(context)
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
            view.onHover = { [weak self] in self?.hover(i) }
            list.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: list.widthAnchor, constant: -16).isActive = true
        }
        list.edgeInsets.bottom = rows.isEmpty ? 0 : 8
        list.edgeInsets.top = rows.isEmpty ? 0 : 6
        line.isHidden = rows.isEmpty
        let colors = themeColors
        if appearance?.name != colors.appearance.name { appearance = colors.appearance }
        glass.layer?.backgroundColor = colors.surface.cgColor
        let dark = Theme.isDark(colors.appearance)
        line.layer?.backgroundColor = (dark ? NSColor.white.withAlphaComponent(0.09) : NSColor.black.withAlphaComponent(0.08)).cgColor
        glass.layer?.borderColor = (dark ? NSColor.white.withAlphaComponent(0.14) : NSColor.black.withAlphaComponent(0.18)).cgColor
        // 入力欄の左のアイコン：空のときと検索の行では虫眼鏡、それ以外では選択中の候補のファビコン
        let current = rows.indices.contains(selected) ? rows[selected] : nil
        if input.isEmpty || current == nil || current!.isSearchLike || site != nil {
            icon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        } else {
            icon.image = image(for: current!)
        }
        badge.isHidden = site == nil
        badge.stringValue = site.map { " \($0.name) " } ?? ""
        badge.layer?.backgroundColor = themeColors.accent.withAlphaComponent(0.18).cgColor
        badge.textColor = .labelColor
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
        // 変換中は候補の更新とインライン補完を行わない
        guard !isComposing else { return }
        completionSuffix = ""
        completionHost = nil
        lastEditWasDeletion = suppressCompletion
        if !suppressCompletion, site == nil { applyCompletion() }
        suppressCompletion = false
        selected = 0
        fetched = []
        update()
        guard fetchesSuggestions, browser.state.settings.suggestions else { return }
        suggester.fetch(input, engine: browser.state.settings.searchEngine) { [weak self] words in
            guard let self, !self.isComposing else { return }
            self.fetched = words
            self.update()
        }
    }

    /// 入力がホスト名の先頭に一致する履歴があれば、続きを選択状態で足す（9.3）
    private func applyCompletion() {
        let text = field.stringValue
        let length = (text as NSString).length
        guard let editor = field.currentEditor() as? NSTextView, editor.selectedRange() == NSRange(location: length, length: 0),
              let host = search.completion(for: text) else { return }
        let lower = text.lowercased()
        let prefix = lower.hasPrefix("www.") ? String(lower.dropFirst(4)) : lower
        guard host.hasPrefix(prefix) else { return }
        let suffix = String(host.dropFirst(prefix.count))
        guard !suffix.isEmpty else { return }
        field.stringValue = text + suffix
        editor.setSelectedRange(NSRange(location: length, length: (suffix as NSString).length))
        completionSuffix = suffix
        completionHost = host
    }

    /// 補完の続きを確定する（→ や End）
    private func acceptCompletion() {
        guard !completionSuffix.isEmpty else { return }
        completionSuffix = ""
        completionHost = nil
        update()
    }

    // 変換中の Enter・Tab・Esc・↑↓ は入力メソッドが受け取るので、ここには確定後のものだけが届く
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.deleteBackward(_:)) where site == nil, #selector(NSResponder.deleteForward(_:)),
             #selector(NSResponder.deleteWordBackward(_:)), #selector(NSResponder.deleteToBeginningOfLine(_:)):
            suppressCompletion = true
            return false
        case #selector(NSResponder.moveRight(_:)), #selector(NSResponder.moveToEndOfLine(_:)),
             #selector(NSResponder.moveToEndOfParagraph(_:)), #selector(NSResponder.moveToEndOfDocument(_:)):
            acceptCompletion()
            return false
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

    /// ポインタを載せた行を選ぶ
    private func hover(_ index: Int) {
        guard index != selected, rows.indices.contains(index) else { return }
        selected = index
        renderRows()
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

    /// 後ろのページへポインタの動きを渡さない（カーソルが変わらないように）
    override func mouseMoved(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}

    func close() {
        suggester.cancel()
        if ownsSearch { search.cancel() }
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
        case .newTab:
            let id = browser.openTab(url: url, origin: .user, select: true)
            onOpen?(id)
        case .currentTab(let id):
            onOpen?(id)
            browser.load(url, inTab: id)
        }
    }
}

/// 候補の 1 行（Arc と同じ）：左にアイコンの箱、題名と URL、右に「タブに切り替え →」
@MainActor
private final class RowView: NSView {
    var onClick: (() -> Void)?
    var onHover: (() -> Void)?
    private let selected: Bool
    private let iconBox = NSView()
    private var area: NSTrackingArea?

    init(_ row: Suggestion, image: NSImage?, highlight: String?, selected: Bool) {
        self.selected = selected
        super.init(frame: .zero)
        wantsLayer = true
        let icon = NSImageView(image: image ?? NSImage())
        icon.contentTintColor = .secondaryLabelColor
        icon.imageScaling = .scaleProportionallyDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        // 選んでいる行は、アイコンを白い箱に入れて浮かせる
        iconBox.wantsLayer = true
        iconBox.layer?.cornerRadius = Theme.buttonRadius
        iconBox.layer?.cornerCurve = .continuous
        iconBox.translatesAutoresizingMaskIntoConstraints = false
        iconBox.addSubview(icon)
        let title = NSTextField(labelWithAttributedString: Self.title(row, highlight: highlight))
        title.lineBreakMode = .byTruncatingTail
        title.maximumNumberOfLines = 1
        title.cell?.wraps = false
        title.cell?.truncatesLastVisibleLine = true
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        var views: [NSView] = [iconBox, title]
        if row.isOpenTab {
            let hint = NSTextField(labelWithString: String(localized: "タブに切り替え"))
            hint.textColor = selected ? .secondaryLabelColor : .tertiaryLabelColor
            hint.font = .systemFont(ofSize: 12, weight: .semibold)
            hint.setContentHuggingPriority(.required, for: .horizontal)
            let go = NSImageView(image: Theme.symbol("arrow.right", size: 11, weight: .bold) ?? NSImage())
            go.wantsLayer = true
            go.layer?.cornerRadius = Theme.buttonRadius
            go.layer?.backgroundColor = (selected ? NSColor.labelColor.withAlphaComponent(0.36) : NSColor.labelColor.withAlphaComponent(0.06)).cgColor
            go.contentTintColor = selected ? NSColor.windowBackgroundColor : .secondaryLabelColor
            go.translatesAutoresizingMaskIntoConstraints = false
            go.widthAnchor.constraint(equalToConstant: 24).isActive = true
            go.heightAnchor.constraint(equalToConstant: 24).isActive = true
            views.append(NSView())
            views.append(hint)
            views.append(go)
        }
        let stack = NSStackView(views: views)
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            iconBox.widthAnchor.constraint(equalToConstant: 24),
            iconBox.heightAnchor.constraint(equalToConstant: 24),
            icon.centerXAnchor.constraint(equalTo: iconBox.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: iconBox.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        self.area = area
    }

    override func mouseMoved(with event: NSEvent) { onHover?() }

    /// 「題名 — 短くした URL」。入力の最初の語に一致する部分を太字にする
    private static func title(_ row: Suggestion, highlight: String?) -> NSAttributedString {
        let size: CGFloat = 13.5
        let text = NSMutableAttributedString(string: row.title, attributes: [.font: NSFont.systemFont(ofSize: size, weight: .medium), .foregroundColor: NSColor.labelColor])
        // 元の題名の上で大文字小文字を無視して探す（小文字にすると長さが変わる文字（İ など）があり、位置がずれて落ちる）
        if let highlight, !highlight.isEmpty, let range = row.title.range(of: highlight, options: [.caseInsensitive]) {
            text.addAttribute(.font, value: NSFont.systemFont(ofSize: size, weight: .bold), range: NSRange(range, in: row.title))
        }
        if let detail = row.detail, !detail.isEmpty {
            let separator = row.isSearchLike ? "  " : "  —  "
            text.append(NSAttributedString(string: separator + detail, attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.secondaryLabelColor]))
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        text.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: text.length))
        return text
    }

    override func layout() {
        super.layout()
        let dark = Theme.isDark(effectiveAppearance)
        layer?.cornerRadius = Theme.rowRadius
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = selected ? (dark ? NSColor.white.withAlphaComponent(0.07) : NSColor.black.withAlphaComponent(0.06)).cgColor : nil
        iconBox.layer?.backgroundColor = selected ? NSColor.white.cgColor : nil
        iconBox.layer?.shadowOpacity = selected ? 0.2 : 0
        iconBox.layer?.shadowRadius = 1.5
        iconBox.layer?.shadowOffset = CGSize(width: 0, height: -1)
        if selected, let icon = iconBox.subviews.first as? NSImageView { icon.contentTintColor = NSColor(white: 0.12, alpha: 1) }
    }

    override func mouseUp(with event: NSEvent) { onClick?() }
}
