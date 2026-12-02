import AppKit

/// サイドバー（9.1）。今は最小限：今のページのドメイン、ピン留め（フォルダを含む）、タブ。
/// TODO(F-02)：お気に入りのタイル、Space 名と切り替え欄、区切り線、閉じるボタン、ドラッグ、右クリック、差分での更新、
/// 登録可能なドメインの強調（10.2、Public Suffix List）
@MainActor
final class SidebarView: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate {
    private let browser: Browser
    private let domainLabel = NSTextField(labelWithString: "")
    private let outline = NSOutlineView()
    private var roots: [Item] = []
    private var isSyncingSelection = false

    /// 行。NSOutlineView は項目の同一性で開閉を覚えるので、ID ごとに同じオブジェクトを使い回す
    final class Item {
        let id: UUID
        var title = ""
        var isFolder = false
        var children: [Item] = []
        init(id: UUID) { self.id = id }
    }
    private var items: [UUID: Item] = [:]

    init(browser: Browser) {
        self.browser = browser
        super.init(frame: .zero)
        build()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        domainLabel.font = .systemFont(ofSize: 12, weight: .medium)
        domainLabel.textColor = .secondaryLabelColor
        domainLabel.lineBreakMode = .byTruncatingHead
        domainLabel.translatesAutoresizingMaskIntoConstraints = false

        let column = NSTableColumn(identifier: .init("title"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.rowHeight = 30
        outline.style = .sourceList
        outline.backgroundColor = .clear
        outline.indentationPerLevel = 12
        outline.dataSource = self
        outline.delegate = self

        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false

        addSubview(domainLabel)
        addSubview(scroll)
        NSLayoutConstraint.activate([
            // 上の 36pt は信号機のボタンの場所
            domainLabel.topAnchor.constraint(equalTo: topAnchor, constant: 40),
            domainLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            domainLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            scroll.topAnchor.constraint(equalTo: domainLabel.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
        ])
    }

    // MARK: - 描画

    func render() {
        let space = browser.activeSpace
        roots = space.pinned.map(item(for:)) + space.tabs.map { item(for: .tab($0)) }
        outline.reloadData()
        for case let node in space.pinned.flatMap(Self.folders) where node.isOpen {
            outline.expandItem(items[node.id])
        }
        syncSelection()
        renderDomain()
    }

    /// 表示中のページのホスト名。読み込みが確定した URL のものだけを出す（10.2）
    private func renderDomain() {
        guard let url = browser.selectedTab?.url, let host = url.host(percentEncoded: true) else {
            domainLabel.stringValue = ""
            return
        }
        // 国際化ドメイン名は変換せず Punycode のまま出す
        domainLabel.stringValue = url.scheme == "http" ? "保護されていない — \(host)" : host
    }

    private func syncSelection() {
        isSyncingSelection = true
        defer { isSyncingSelection = false }
        if let id = browser.selectedTabID, let item = items[id] {
            let row = outline.row(forItem: item)
            if row >= 0 { outline.selectRowIndexes([row], byExtendingSelection: false) }
        } else {
            outline.deselectAll(nil)
        }
    }

    private func item(for node: Node) -> Item {
        let item = items[node.id] ?? Item(id: node.id)
        items[node.id] = item
        switch node {
        case .tab(let tab):
            item.title = tab.customTitle ?? tab.title
            item.isFolder = false
            item.children = []
        case .folder(let folder):
            item.title = folder.name
            item.isFolder = true
            item.children = folder.children.map(self.item(for:))
        }
        return item
    }

    private static func folders(_ node: Node) -> [Folder] {
        guard case .folder(let folder) = node else { return [] }
        return [folder] + folder.children.flatMap(folders)
    }

    // MARK: - NSOutlineViewDataSource

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? Item)?.children.count ?? roots.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? Item)?.children[index] ?? roots[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? Item)?.isFolder ?? false
    }

    // MARK: - NSOutlineViewDelegate

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let item = item as? Item else { return nil }
        let id = NSUserInterfaceItemIdentifier("cell")
        let cell = outlineView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? {
            let cell = NSTableCellView()
            cell.identifier = id
            let text = NSTextField(labelWithString: "")
            text.lineBreakMode = .byTruncatingTail
            text.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(text)
            cell.textField = text
            NSLayoutConstraint.activate([
                text.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }()
        cell.textField?.stringValue = item.title
        cell.textField?.font = item.isFolder ? .systemFont(ofSize: 13, weight: .semibold) : .systemFont(ofSize: 13)
        return cell
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        !((item as? Item)?.isFolder ?? true)
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !isSyncingSelection, let item = outline.item(atRow: outline.selectedRow) as? Item else { return }
        browser.selectTab(item.id)
    }
}
