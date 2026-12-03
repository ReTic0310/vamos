import Foundation

/// 1 つのウィンドウから見た Browser（9.16）。画面の部品はこれを通して読み書きする。
/// - 読むとき：そのウィンドウの見え方（表示中の Space、選んでいるタブ、分割、サイドバー）で見た状態を返す。今のウィンドウを替えない
/// - 変えるとき：先にそのウィンドウを今のウィンドウにしてから、Browser に頼む（別のウィンドウへ落としたときなども、落とした側で動く）
@MainActor
final class WindowBrowser {
    let model: Browser
    let windowID: UUID
    private var cache: (revision: Int, focused: UUID?, state: BrowserState)?

    init(model: Browser, windowID: UUID) {
        self.model = model
        self.windowID = windowID
    }

    /// このウィンドウから見た状態
    var state: BrowserState {
        if model.focusedWindowID == windowID { return model.state }
        if let cache, cache.revision == model.revision, cache.focused == model.focusedWindowID { return cache.state }
        let state = model.window(windowID).map(model.state.projected(for:)) ?? model.state
        cache = (model.revision, model.focusedWindowID, state)
        return state
    }

    /// このウィンドウを今のウィンドウにして、Browser を返す
    @discardableResult
    func focus() -> Browser {
        model.focusWindow(windowID)
        return model
    }

    // MARK: 読み取り

    var activeSpace: Space {
        let state = state
        return state.space(state.activeSpaceID) ?? state.spaces[0]
    }

    var selectedTabID: UUID? { activeSpace.selectedTabID }
    var selectedTab: Tab? { selectedTabID.flatMap { state.tab($0) } }

    var displayedSplit: Split? {
        guard let split = activeSpace.split, let selected = selectedTabID, split.contains(selected) else { return nil }
        return split
    }

    var canReopenClosedTab: Bool { model.canReopenClosedTab }

    /// そのタブの Web 表示を、このウィンドウに載せてよいか（9.16）
    func shows(_ tab: UUID) -> Bool { model.shows(tab, in: windowID) }

    /// このウィンドウでタブの写しをクリックした：本物の Web 表示をこちらへ移す
    func claim(_ tab: UUID) { model.claim(tab, in: windowID) }

    // MARK: 変更（このウィンドウで行う）

    @discardableResult
    func openTab(id: UUID = UUID(), url: URL, origin: Browser.Origin, select: Bool) -> UUID {
        focus().openTab(id: id, url: url, origin: origin, select: select)
    }
    func selectTab(_ id: UUID) { focus().selectTab(id) }
    /// そのタブを表示する。ほかの Space のタブなら、その Space へ移る
    func reveal(_ id: UUID) { focus().reveal(id) }
    /// ⌃Tab の並び（9.18）
    func recentTabs(limit: Int = TabSwitcherSession.limit) -> [UUID] { focus().recentTabs(limit: limit) }
    func selectAdjacentTab(offset: Int) { focus().selectAdjacentTab(offset: offset) }
    func selectTab(atIndex n: Int) { focus().selectTab(atIndex: n) }
    func closeSelectedTab() { focus().closeSelectedTab() }
    func closeTab(_ id: UUID, returnTo: UUID? = nil, remember: Bool = true) { focus().closeTab(id, returnTo: returnTo, remember: remember) }
    func clearTabs() { focus().clearTabs() }
    func load(_ url: URL, inTab id: UUID) { focus().load(url, inTab: id) }
    @discardableResult
    func createSpace(name: String, color: String, profileID: UUID) -> UUID { focus().createSpace(name: name, color: color, profileID: profileID) }
    func setSpaceIcon(_ id: UUID, _ icon: String?) { focus().setSpaceIcon(id, icon) }
    func updateSpace(_ id: UUID, name: String? = nil, color: String? = nil, theme: SpaceTheme? = nil, profileID: UUID? = nil) {
        focus().updateSpace(id, name: name, color: color, theme: theme, profileID: profileID)
    }
    func deleteSpace(_ id: UUID) { focus().deleteSpace(id) }
    func switchSpace(_ id: UUID) { focus().switchSpace(id) }
    func switchSpace(offset: Int) { focus().switchSpace(offset: offset) }
    func switchSpace(atIndex n: Int) { focus().switchSpace(atIndex: n) }
    func moveSpace(_ id: UUID, to index: Int) { focus().moveSpace(id, to: index) }
    @discardableResult
    func reopenClosedTab() -> UUID? { focus().reopenClosedTab() }
    @discardableResult
    func restoreArchived(_ entry: ArchivedTab) -> UUID? { focus().restoreArchived(entry) }
    func deleteArchived(_ entry: ArchivedTab) { focus().deleteArchived(entry) }
    @discardableResult
    func toggleBlockerException(host: String?) -> Bool { focus().toggleBlockerException(host: host) }
    func move(_ id: UUID, to destination: Browser.Destination) { focus().move(id, to: destination) }
    func togglePin(_ id: UUID) { focus().togglePin(id) }
    func togglePinSelected() { focus().togglePinSelected() }
    func rename(_ id: UUID, to name: String) { focus().rename(id, to: name) }
    func returnToSaved(_ id: UUID) { focus().returnToSaved(id) }
    func saveCurrentURL(_ id: UUID) { focus().saveCurrentURL(id) }
    func deleteItem(_ id: UUID) { focus().deleteItem(id) }
    @discardableResult
    func createFolder(name: String = String(localized: "新しいフォルダ"), parent: UUID? = nil) -> UUID { focus().createFolder(name: name, parent: parent) }
    func setFolderOpen(_ id: UUID, _ isOpen: Bool) { focus().setFolderOpen(id, isOpen) }
    func deleteFolder(_ id: UUID) { focus().deleteFolder(id) }
    func setSidebarPinned(_ pinned: Bool) { focus().setSidebarPinned(pinned) }
    func setURLBarMode(_ mode: URLBarMode) { focus().setURLBarMode(mode) }
    func setSidebarWidth(_ width: Double) { focus().setSidebarWidth(width) }
    func updateSettings(_ body: (inout Settings) -> Void) { focus().updateSettings(body) }
    @discardableResult
    func makeSplit(left: UUID, right: UUID) -> Bool { focus().makeSplit(left: left, right: right) }
    @discardableResult
    func splitWithPrevious() -> Bool { focus().splitWithPrevious() }
    func unsplit() { focus().unsplit() }
    func setSplitRatio(_ ratio: Double) { focus().setSplitRatio(ratio) }
}
