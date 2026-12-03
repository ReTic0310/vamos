import AppKit

/// ライブラリ（Arc の Library にならう。9.5・9.11・F-13）。サイドバーの切り替え欄の左のボタンで、サイドバーの位置に広げて出す。
/// 左に分類（アーカイブ・履歴・ダウンロード）、右に検索欄と、日付ごとにまとめた一覧。
/// 行を押すと開く（アーカイブは元に戻す）。ホバーで行の右に操作（削除・戻す・Finder で表示・中止）を出す。
/// 左下の ← か Esc で閉じる
@MainActor
final class LibraryView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    enum Category: CaseIterable {
        case archive, history, downloads

        var title: String {
            switch self {
            case .archive: "アーカイブ"
            case .history: "履歴"
            case .downloads: "ダウンロード"
            }
        }

        var symbol: String {
            switch self {
            case .archive: "archivebox"
            case .history: "clock.arrow.circlepath"
            case .downloads: "arrow.down.circle"
            }
        }
    }

    /// 一覧の 1 行の中身
    enum Payload {
        case archive(ArchivedTab)
        case history(HistoryEntry)
        case download(UUID)
    }

    struct Item {
        var title: String
        var detail: String
        var url: URL?
        var date: Date
        var payload: Payload
    }

    private enum Line {
        case section(String)
        case item(Item)
    }

    private let browser: Browser
    private let favicons: FaviconStore
    private let history: HistoryStore
    private let downloads: DownloadManager
    private(set) var category: Category
    var onClose: (() -> Void)?

    private let background = ThemeBackgroundView()
    private let column = NSStackView()
    private var categoryButtons: [CategoryButton] = []
    private let back = IconButton("arrow.left", "ライブラリを閉じる（Esc）")
    private let searchBox = NSView()
    private let searchIcon = NSImageView()
    private let search = NSTextField()
    private let scroll = NSScrollView()
    private let table = NSTableView()
    private let empty = NSTextField(labelWithString: "")
    private var lines: [Line] = []
    /// 履歴は多いので、出すのは新しい順にこの数まで（検索すると、その中から）
    private static let historyLimit = 400

    init(browser: Browser, favicons: FaviconStore, history: HistoryStore, downloads: DownloadManager, category: Category) {
        self.browser = browser
        self.favicons = favicons
        self.history = history
        self.downloads = downloads
        self.category = category
        super.init(frame: .zero)
        build()
        reload()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { true }
    override func cancelOperation(_ sender: Any?) { close() }
    // 裏のページに届かせない
    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(self) }
    override func scrollWheel(with event: NSEvent) {}

    private func build() {
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.22
        layer?.shadowRadius = 16
        layer?.shadowOffset = CGSize(width: 4, height: 0)
        background.translatesAutoresizingMaskIntoConstraints = false
        addSubview(background)

        column.orientation = .vertical
        column.spacing = 6
        column.translatesAutoresizingMaskIntoConstraints = false
        for item in Category.allCases {
            let button = CategoryButton(item)
            button.onClick = { [weak self] in self?.select(item) }
            categoryButtons.append(button)
            column.addArrangedSubview(button)
        }
        addSubview(column)
        back.onClick = { [weak self] in self?.close() }
        addSubview(back)

        searchBox.wantsLayer = true
        searchBox.layer?.cornerRadius = 10
        searchBox.layer?.cornerCurve = .continuous
        searchBox.translatesAutoresizingMaskIntoConstraints = false
        searchIcon.image = Theme.symbol("magnifyingglass", size: 12.5)
        searchIcon.translatesAutoresizingMaskIntoConstraints = false
        search.isBordered = false
        search.drawsBackground = false
        search.focusRingType = .none
        search.font = .systemFont(ofSize: Theme.textSize, weight: .medium)
        search.cell?.usesSingleLineMode = true
        search.cell?.isScrollable = true
        search.delegate = self
        search.translatesAutoresizingMaskIntoConstraints = false
        searchBox.addSubview(searchIcon)
        searchBox.addSubview(search)
        addSubview(searchBox)

        let tableColumn = NSTableColumn(identifier: .init("item"))
        tableColumn.resizingMask = .autoresizingMask
        table.addTableColumn(tableColumn)
        table.headerView = nil
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.style = .plain
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.focusRingType = .none
        table.dataSource = self
        table.delegate = self
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 12, right: 0)
        scroll.useThinScroller()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)

        empty.alignment = .center
        empty.font = .systemFont(ofSize: Theme.textSize, weight: .medium)
        empty.translatesAutoresizingMaskIntoConstraints = false
        addSubview(empty)

        NSLayoutConstraint.activate([
            background.leadingAnchor.constraint(equalTo: leadingAnchor),
            background.trailingAnchor.constraint(equalTo: trailingAnchor),
            background.topAnchor.constraint(equalTo: topAnchor),
            background.bottomAnchor.constraint(equalTo: bottomAnchor),
            column.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            column.widthAnchor.constraint(equalToConstant: 92),
            column.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -20),
            back.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            back.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            searchBox.leadingAnchor.constraint(equalTo: column.trailingAnchor, constant: 10),
            searchBox.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            searchBox.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            searchBox.heightAnchor.constraint(equalToConstant: 32),
            searchIcon.leadingAnchor.constraint(equalTo: searchBox.leadingAnchor, constant: 10),
            searchIcon.centerYAnchor.constraint(equalTo: searchBox.centerYAnchor),
            search.leadingAnchor.constraint(equalTo: searchIcon.trailingAnchor, constant: 7),
            search.trailingAnchor.constraint(equalTo: searchBox.trailingAnchor, constant: -10),
            search.centerYAnchor.constraint(equalTo: searchBox.centerYAnchor),
            scroll.leadingAnchor.constraint(equalTo: searchBox.leadingAnchor, constant: -4),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            scroll.topAnchor.constraint(equalTo: searchBox.bottomAnchor, constant: 8),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor, constant: -20),
        ])
        render()
    }

    /// 地の色と文字の色を今の Space に合わせる
    func render() {
        let colors = Theme.colors
        appearance = colors.appearance
        background.apply(colors.palette)
        searchBox.layer?.backgroundColor = colors.field.cgColor
        searchIcon.contentTintColor = colors.fg2
        search.textColor = colors.fg
        search.placeholderAttributedString = NSAttributedString(string: "\(category.title)を検索…", attributes: [
            .foregroundColor: colors.fg3, .font: NSFont.systemFont(ofSize: Theme.textSize, weight: .medium),
        ])
        empty.textColor = colors.fg3
        for button in categoryButtons { button.isSelected = button.category == category }
        back.needsDisplay = true
        table.reloadData()
    }

    func focus() { window?.makeFirstResponder(search) }

    func select(_ category: Category) {
        guard category != self.category else { return }
        self.category = category
        search.stringValue = ""
        reload()
        render()
        table.scroll(.zero)
    }

    func close() {
        guard superview != nil else { return }
        removeFromSuperview()
        onClose?()
    }

    // MARK: - 中身

    func reload() {
        let query = search.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        func matches(_ item: Item) -> Bool {
            let haystack = (item.title + " " + (item.url?.absoluteString ?? item.detail)).lowercased()
            return words.allSatisfy { haystack.contains($0) }
        }
        var items: [Item]
        switch category {
        case .archive:
            items = browser.state.archive.map {
                Item(title: $0.title.isEmpty ? CommandBarModel.shortURL($0.url) : $0.title, detail: CommandBarModel.shortURL($0.url),
                     url: $0.url, date: $0.archivedAt, payload: .archive($0))
            }
        case .history:
            items = history.all(profileID: browser.activeSpace.profileID)
                .sorted { $0.lastVisit > $1.lastVisit }
                .map { Item(title: $0.title.isEmpty ? CommandBarModel.shortURL($0.url) : $0.title, detail: CommandBarModel.shortURL($0.url),
                            url: $0.url, date: $0.lastVisit, payload: .history($0)) }
        case .downloads:
            items = downloads.items.sorted { $0.startedAt > $1.startedAt }.map {
                Item(title: $0.filename, detail: Self.status($0), url: $0.destination, date: $0.startedAt, payload: .download($0.id))
            }
        }
        items = items.filter(matches)
        if category == .history { items = Array(items.prefix(Self.historyLimit)) }
        lines = Self.group(items, now: Date())
        empty.stringValue = query.isEmpty ? "\(category.title)はまだありません" : "見つかりません"
        empty.isHidden = !items.isEmpty
        table.reloadData()
    }

    /// 日付の見出しを挟む（今日・昨日・n 日前・n 週間前・n か月前・n 年前）
    private static func group(_ items: [Item], now: Date) -> [Line] {
        var lines: [Line] = []
        var last: String?
        for item in items {
            let title = section(for: item.date, now: now)
            if title != last {
                lines.append(.section(title))
                last = title
            }
            lines.append(.item(item))
        }
        return lines
    }

    nonisolated static func section(for date: Date, now: Date, calendar: Calendar = .current) -> String {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        switch days {
        case ..<1: return "今日"
        case 1: return "昨日"
        case 2..<7: return "\(days) 日前"
        case 7..<30: return "\(days / 7) 週間前"
        case 30..<365: return "\(max(1, days / 30)) か月前"
        default: return "\(days / 365) 年前"
        }
    }

    private static func status(_ item: DownloadManager.Item) -> String {
        switch item.status {
        case .running:
            if let fraction = item.fraction { return "ダウンロード中… \(Int(fraction * 100))%" }
            return "ダウンロード中…"
        case .finished:
            return ByteCountFormatter.string(fromByteCount: max(item.completed, item.total), countStyle: .file)
        case .failed(let message): return "失敗：\(message)"
        case .cancelled: return "中止しました"
        }
    }

    private func icon(for item: Item) -> NSImage? {
        switch item.payload {
        case .download:
            if let path = item.url?.path, FileManager.default.fileExists(atPath: path) { return NSWorkspace.shared.icon(forFile: path) }
            return Theme.symbol("doc", size: 14, weight: .regular)
        default:
            return favicons.image(for: item.url) ?? Theme.symbol("globe", size: 13, weight: .regular)
        }
    }

    // MARK: - 操作

    /// 行を押した：アーカイブは戻す、履歴は新しいタブで開く、ダウンロードは終わっていれば開く
    private func open(_ item: Item) {
        switch item.payload {
        case .archive(let entry):
            browser.restoreArchived(entry)
            close()
        case .history(let entry):
            browser.openTab(url: entry.url, origin: .user, select: true)
            close()
        case .download:
            if let url = item.url, FileManager.default.fileExists(atPath: url.path) { NSWorkspace.shared.open(url) }
        }
    }

    private func actions(for item: Item) -> [(String, String, () -> Void)] {
        switch item.payload {
        case .archive(let entry):
            return [
                ("trash", "アーカイブから消す", { [weak self] in self?.browser.deleteArchived(entry); self?.reload() }),
                ("arrow.uturn.backward", "タブに戻す", { [weak self] in self?.open(item) }),
            ]
        case .history(let entry):
            return [("trash", "履歴から消す", { [weak self] in
                guard let self else { return }
                self.history.remove(profileID: self.browser.activeSpace.profileID, url: entry.url)
                self.reload()
            })]
        case .download(let id):
            guard let download = downloads.items.first(where: { $0.id == id }) else { return [] }
            if download.status == .running {
                return [("xmark", "中止", { [weak self] in self?.downloads.cancel(id) })]
            }
            return [("magnifyingglass", "Finder で表示", { [weak self] in self?.downloads.reveal(id) })]
        }
    }

    // MARK: - NSTableView

    func numberOfRows(in tableView: NSTableView) -> Int { lines.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if case .section = lines[row] { return row == 0 ? 26 : 34 }
        return 44
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch lines[row] {
        case .section(let title):
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 11.5, weight: .semibold)
            label.textColor = Theme.colors.fg2
            let view = NSView()
            label.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 10),
                label.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -4),
            ])
            return view
        case .item(let item):
            let view = LibraryRow(title: item.title, detail: item.detail, icon: icon(for: item), actions: actions(for: item))
            view.onClick = { [weak self] in self?.open(item) }
            return view
        }
    }

    // MARK: - 検索欄

    func controlTextDidChange(_ notification: Notification) { reload() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            if search.stringValue.isEmpty { close() } else { search.stringValue = ""; reload() }
            return true
        }
        return false
    }
}

/// 左の分類のボタン：アイコンの下に名前。選んでいるものは淡い板を敷く（Arc と同じ）
@MainActor
private final class CategoryButton: HoverView {
    let category: LibraryView.Category
    var onClick: (() -> Void)?
    var isSelected = false { didSet { needsDisplay = true } }

    init(_ category: LibraryView.Category) {
        self.category = category
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityRole(.button)
        setAccessibilityLabel(category.title)
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: 92), heightAnchor.constraint(equalToConstant: 66)])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        let colors = Theme.colors
        if isSelected || isHovered {
            (isSelected ? colors.tile.blended(withFraction: 0.4, of: colors.hover) ?? colors.tile : colors.hover).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: Theme.tileRadius, yRadius: Theme.tileRadius).fill()
        }
        let tint = isSelected || isHovered ? colors.fg : colors.fg2
        if let image = Theme.symbol(category.symbol, size: 19, weight: .regular)?.tinted(tint) {
            image.draw(in: NSRect(x: bounds.midX - image.size.width / 2, y: bounds.height - 14 - image.size.height, width: image.size.width, height: image.size.height))
        }
        let label = NSAttributedString(string: category.title, attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: tint,
        ])
        let size = label.size()
        label.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: 11))
    }

    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }

    override func accessibilityPerformPress() -> Bool { onClick?(); return true }
}

/// 一覧の 1 行：ファビコン、題名、URL（または状態）。ホバーで右に操作のボタンを出す
@MainActor
private final class LibraryRow: HoverView {
    var onClick: (() -> Void)?
    private let buttons: NSStackView

    init(title: String, detail: String, icon: NSImage?, actions: [(String, String, () -> Void)]) {
        let colors = Theme.colors
        buttons = NSStackView(views: actions.map { symbol, tip, run in
            let button = IconButton(symbol, tip, size: 26)
            button.symbolSize = 12.5
            button.onClick = run
            return button
        })
        super.init(frame: .zero)
        let image = NSImageView(image: icon ?? NSImage())
        image.imageScaling = .scaleProportionallyUpOrDown
        image.contentTintColor = colors.fg2
        let name = NSTextField(labelWithString: title)
        name.font = .systemFont(ofSize: Theme.textSize, weight: .medium)
        name.textColor = colors.fg
        name.lineBreakMode = .byTruncatingTail
        let sub = NSTextField(labelWithString: detail)
        sub.font = .systemFont(ofSize: 11.5)
        sub.textColor = colors.fg2
        sub.lineBreakMode = .byTruncatingMiddle
        let texts = NSStackView(views: [name, sub])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 1
        buttons.spacing = 0
        buttons.isHidden = true
        for view in [image, texts, buttons] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        sub.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            image.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            image.centerYAnchor.constraint(equalTo: centerYAnchor),
            image.widthAnchor.constraint(equalToConstant: 16),
            image.heightAnchor.constraint(equalToConstant: 16),
            texts.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 10),
            texts.centerYAnchor.constraint(equalTo: centerYAnchor),
            texts.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            texts.trailingAnchor.constraint(lessThanOrEqualTo: buttons.leadingAnchor, constant: -4).withPriority(.defaultHigh),
            buttons.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            buttons.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    override func hoverChanged() {
        super.hoverChanged()
        buttons.isHidden = !isHovered
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isHovered else { return }
        Theme.colors.hover.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: Theme.rowRadius, yRadius: Theme.rowRadius).fill()
    }

    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
}
