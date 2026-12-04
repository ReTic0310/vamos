import Foundation

/// 状態の変更の種類（保存をどれだけ待ってまとめるか。13 章）
enum StateChange: Sendable {
    /// タブ・Space・選択・設定など。すぐに（0.5 秒後に）保存する
    case structure
    /// ページの題名と URL だけ。ページは題名を何度も変える（未読数・時計）ので、長く待ってまとめる。
    /// 終了とスリープの前には同期で書き切る
    case content
}

/// アプリの唯一の状態（6.1、6.3）。
/// 状態を変えるのはこのクラスのメソッドだけとし、UI は `state` を読むだけにする。
/// WebKit には依存しない。WebView の生成や破棄は `onEvent` で外（TabRuntime）へ頼む。
@MainActor
final class Browser {
    /// 外へ知らせること
    enum Event: Equatable {
        /// 状態が変わった。UI は描き直す
        case changed
        /// このタブを裏で読み込んでおく（⌘ クリックで開いたタブなど）
        case preload(UUID)
        /// 今の WebView でこの URL を開く（⌘L からの確定など）
        case load(UUID, URL)
        /// WebView を破棄する。`removeSavedState` なら `tabs/<ID>.state` も消す
        case discard([UUID], removeSavedState: Bool)
        /// このデータストアを消す。済んだら `dataStoreRemoved` を呼んでもらう（9.2）
        case removeDataStore(UUID)
        /// プロファイルを消した（その履歴も消す）
        case profileRemoved(UUID)
        /// 広告ブロックを切るサイトが変わった（開いているタブに当て直す）
        case blockerExceptionsChanged
        /// そのプロファイルの、そのホストの拡大率が変わった（開いているタブに当て直す）
        case zoomChanged(profileID: UUID, host: String)
    }

    private(set) var state: BrowserState {
        didSet { revision &+= 1 }
    }
    /// 状態が変わるたびに増える（ウィンドウから見た状態の作り直しに使う）
    private(set) var revision = 0
    var onEvent: ((Event) -> Void)?
    /// 状態が変わるたびに保存を頼む先（StateStore.scheduleSave）。変更の種類で、待つ長さを変える
    var persist: ((BrowserState, StateChange) -> Void)?
    /// テストで時刻を固定するため
    var now: () -> Date = Date.init

    /// ページが開いたタブ → 開いた元のタブ。`window.close()` で戻る先（保存しない）
    private var openers: [UUID: UUID] = [:]
    /// 選んだ順（新しいものが末尾）。「直前に見ていたタブ」に使う（保存しない）。今のウィンドウのもの
    var visited: [UUID] = []
    /// ほかのウィンドウの「選んだ順」
    private var visitedByWindow: [UUID: [UUID]] = [:]
    /// 同じタブを複数のウィンドウが表示しようとしたときの決まり（9.16）
    let display = TabDisplay()
    /// 保存しない拡大率（プライベートのウィンドウなど、state にないプロファイル）。終了で消える（9.0）
    var transientZoom: [UUID: [String: Double]] = [:]
    /// どれかのウィンドウ（と今の見え方）で、選んでいるか分割に入っているタブ。ここから外れたタブに時刻を残す（自動アーカイブ。9.5）
    private var heldTabIDs: Set<UUID> = []
    /// タブが状態から消えた（閉じた・アーカイブへ移した・Space やお気に入りを消した）ときに知らせる先。
    /// タブ ID ごとの記録を持つサービス（通知など）が、閉じたタブの分を捨てる
    private var tabsRemovedHandlers: [([UUID]) -> Void] = []

    func onTabsRemoved(_ handler: @escaping ([UUID]) -> Void) {
        tabsRemovedHandlers.append(handler)
    }

    /// 閉じた・消したタブの、保存しない記録（開いた元、本物を載せるウィンドウ）を捨て、消えたタブを知らせる。
    /// 状態を変えたあとに呼ぶ（お気に入りとピン留めを閉じただけなら、タブは残るので知らせない）
    private func forget(_ ids: some Collection<UUID>) {
        guard !ids.isEmpty else { return }
        for id in ids { openers[id] = nil }
        display.tabsRemoved(ids)
        let removed = ids.filter { state.tab($0) == nil }
        guard !removed.isEmpty else { return }
        for handler in tabsRemovedHandlers { handler(removed) }
    }

    init(state: BrowserState) {
        self.state = state.repaired().withWindow()
        heldTabIDs = currentlyHeldTabIDs()
    }

    // MARK: - 読み取り

    var activeSpace: Space {
        // repaired() により activeSpaceID は必ずどれかの Space を指す
        state.space(state.activeSpaceID) ?? state.spaces[0]
    }

    var selectedTabID: UUID? { activeSpace.selectedTabID }

    var selectedTab: Tab? { selectedTabID.flatMap { state.tab($0) } }

    // MARK: - タブを開く

    /// どこから開いたか（9.0 の「新しいタブの位置」）
    enum Origin {
        /// コマンドバーなど。「タブ」の先頭
        case user
        /// ページが開いた。元がタブならその直下、お気に入りかピン留めなら「タブ」の先頭
        case page(opener: UUID)
    }

    /// - Parameter id: ページが開いた窓では、WebView を先に作ってからその ID を渡す
    /// - Parameter spaceID: 開く Space（外部リンクの振り分け。9.15）。nil なら今の Space。選ぶなら、その Space へ切り替える
    @discardableResult
    func openTab(id: UUID = UUID(), url: URL, origin: Origin, select: Bool, spaceID: UUID? = nil) -> UUID {
        // ページが開いたタブは、開いた元を表示しているウィンドウに開く（9.16）
        if case .page(let opener) = origin, let window = window(showing: opener), window != state.focusedWindowID {
            return perform(in: window) { openTab(id: id, url: url, origin: origin, select: select, spaceID: spaceID) }
        }
        // 開いた元をどのウィンドウも表示していない（裏の Space のタブ）：開いた元の Space に開く。今の Space ではないので選ばない
        var spaceID = spaceID, select = select
        if spaceID == nil, case .page(let opener) = origin, let home = homeSpaceID(of: opener), home != state.activeSpaceID {
            spaceID = home
            select = false
        }
        if select, let spaceID, spaceID != state.activeSpaceID, state.space(spaceID) != nil {
            state.activeSpaceID = spaceID
        }
        let url = url.storable
        let tab = Tab(id: id, url: url, title: url.host() ?? url.absoluteString, customTitle: nil, savedURL: nil, lastActiveAt: now())
        let spaceIndex = spaceID.flatMap { id in state.spaces.firstIndex { $0.id == id } } ?? activeSpaceIndex
        var insertAt = 0
        if case .page(let opener) = origin {
            openers[tab.id] = opener
            if let i = state.spaces[spaceIndex].tabs.firstIndex(where: { $0.id == opener }) {
                insertAt = i + 1
            }
        }
        state.spaces[spaceIndex].tabs.insert(tab, at: insertAt)
        if select {
            selectTab(tab.id, notify: false)
        } else {
            onEvent?(.preload(tab.id))
        }
        commit()
        return tab.id
    }

    /// ページが開いたタブか（⌘ クリック・ページが開いた窓。開いた元を覚えているあいだ）
    func isOpenedByPage(_ id: UUID) -> Bool { openers[id] != nil }

    /// ページが開いたタブの、開いた元のタブ（覚えているあいだ。開いた元が閉じていれば nil）
    func opener(of id: UUID) -> UUID? {
        openers[id].flatMap { state.tab($0) == nil ? nil : $0 }
    }

    /// そのタブのある Space（「タブ」かピン留め）。お気に入りは Space に属さないので nil
    private func homeSpaceID(of tab: UUID) -> UUID? {
        switch state.place(of: tab) {
        case .tab(let spaceID)?, .pinned(let spaceID)?: spaceID
        default: nil
        }
    }

    // MARK: - 選択

    func selectTab(_ id: UUID) {
        selectTab(id, notify: true)
    }

    func selectTab(_ id: UUID, notify: Bool) {
        guard state.reachableTabIDs(in: activeSpace).contains(id) else { return }
        // 分割の片方を選んだら、その側を操作の対象にする（9.13）
        if let side = activeSpace.split?.side(of: id) { state.spaces[activeSpaceIndex].split?.activeSide = side }
        let date = now()
        // 離れる側にも時刻を残す。「直前に見ていたタブ」と自動アーカイブの判定に使う
        if let previous = selectedTabID, previous != id {
            state.updateTab(previous) { $0.lastActiveAt = date }
        }
        state.updateTab(id) { $0.lastActiveAt = date }
        state.spaces[activeSpaceIndex].selectedTabID = id
        claimDisplayedTabs()
        noteVisited(id)
        if notify { commit() }
    }

    private func noteVisited(_ id: UUID) {
        visited.removeAll { $0 == id }
        visited.append(id)
        if visited.count > 100 { visited.removeFirst(visited.count - 100) }
    }

    /// ⌃Tab の並び（9.18）：今のタブを先頭に、このウィンドウで最近使った順。Space をまたぐ。
    /// 閉じたタブと、どの Space からも選べなくなったタブは除く
    func recentTabs(limit: Int = TabSwitcherSession.limit) -> [UUID] {
        var result: [UUID] = []
        if let current = selectedTabID { result.append(current) }
        var reachable: Set<UUID>?
        for id in visited.reversed() where result.count < limit {
            guard !result.contains(id), state.tab(id) != nil else { continue }
            if reachable == nil { reachable = state.spaces.reduce(into: Set<UUID>()) { $0.formUnion(state.reachableTabIDs(in: $1)) } }
            guard reachable?.contains(id) == true else { continue }
            result.append(id)
        }
        return result
    }

    /// そのタブを今のウィンドウで表示する。今の Space から選べなければ、そのタブのある Space へ移ってから選ぶ（通知を押したときなど）
    func reveal(_ id: UUID) {
        if !state.reachableTabIDs(in: activeSpace).contains(id) {
            guard let target = homeSpaceID(of: id) ?? state.spaces.first(where: { state.reachableTabIDs(in: $0).contains(id) })?.id else { return }
            state.activeSpaceID = target
        }
        selectTab(id)
    }

    /// サイドバーの並びで次・前へ。端では反対の端へ回る
    func selectAdjacentTab(offset: Int) {
        let order = state.sidebarOrder(spaceID: state.activeSpaceID)
        guard !order.isEmpty else { return }
        let count = order.count
        let next: Int
        if let current = selectedTabID.flatMap({ order.firstIndex(of: $0) }) {
            next = ((current + offset) % count + count) % count
        } else {
            next = offset >= 0 ? 0 : count - 1
        }
        selectTab(order[next])
    }

    /// サイドバーの上から n 番目（1 始まり）
    func selectTab(atIndex n: Int) {
        let order = state.sidebarOrder(spaceID: state.activeSpaceID)
        guard n >= 1, n <= order.count else { return }
        selectTab(order[n - 1])
    }

    // MARK: - 閉じる

    /// ⌘W。選んでいるタブがなければ何もしない
    func closeSelectedTab() {
        guard let id = selectedTabID else { return }
        closeTab(id)
    }

    /// タブは閉じてアーカイブへ。お気に入りとピン留めはアンロードして `savedURL` に戻す（9.1）
    /// `remember`：アーカイブに残すか（⌘⇧T で戻せるか）
    func closeTab(_ id: UUID, returnTo: UUID? = nil, remember: Bool = true) {
        guard let place = state.place(of: id), let tab = state.tab(id) else { return }
        let wasSelected = selectedTabID == id
        // 分割の片方を閉じたら、残った側を全幅で出す（9.13）
        var returnTo = returnTo
        if let split = activeSpace.split, split.contains(id) {
            if wasSelected, returnTo == nil { returnTo = split.other(id) }
            state.spaces[activeSpaceIndex].split = nil
        }
        let orderBefore = state.sidebarOrder(spaceID: state.activeSpaceID)
        if place.isSaved {
            state.updateTab(id) { tab in
                if let saved = tab.savedURL { tab.url = saved }
            }
        } else if case .tab(let spaceID) = place, let s = state.spaces.firstIndex(where: { $0.id == spaceID }) {
            state.spaces[s].tabs.removeAll { $0.id == id }
            if remember { archive(tab, spaceID: spaceID, closedByUser: true) }
            // 裏の Space で分割の片方を閉じたら、戻ったときに残った側を出す（今の Space は下で選び直す）
            if state.spaces[s].selectedTabID == id { state.spaces[s].selectedTabID = state.spaces[s].split?.other(id) }
            if let split = state.spaces[s].split, split.leftTabID == id || split.rightTabID == id {
                state.spaces[s].split = nil
            }
        }
        forget([id])
        if !place.isSaved { visited.removeAll { $0 == id } }
        onEvent?(.discard([id], removeSavedState: true))

        if wasSelected {
            let next = returnTo.flatMap { state.reachableTabIDs(in: activeSpace).contains($0) ? $0 : nil }
                ?? nextSelection(afterClosing: id, orderBefore: orderBefore)
            if let next {
                selectTab(next, notify: false)
            } else {
                state.spaces[activeSpaceIndex].selectedTabID = nil
            }
        }
        commit()
    }

    /// 区切り線の「クリア」（Arc と同じ）：今の Space の「タブ」をすべて閉じる。ピン留めとお気に入りは残す。
    /// 閉じたものは ⌘⇧T で新しい順に戻せる
    func clearTabs() {
        let s = activeSpaceIndex
        let tabs = state.spaces[s].tabs
        guard !tabs.isEmpty else { return }
        let ids = Set(tabs.map(\.id))
        let wasSelected = selectedTabID.map(ids.contains) ?? false
        // 上のタブが最後に戻るよう、下から記録する
        for tab in tabs.reversed() { archive(tab, spaceID: state.spaces[s].id, closedByUser: true) }
        state.spaces[s].tabs = []
        if let split = state.spaces[s].split, ids.contains(split.leftTabID) || ids.contains(split.rightTabID) {
            state.spaces[s].split = nil
        }
        forget(ids)
        visited.removeAll { ids.contains($0) }
        onEvent?(.discard(Array(ids), removeSavedState: true))
        if wasSelected {
            let reachable = state.reachableTabIDs(in: activeSpace)
            if let next = visited.last(where: { reachable.contains($0) }) {
                selectTab(next, notify: false)
            } else {
                state.spaces[s].selectedTabID = nil
            }
        }
        commit()
    }

    /// ページが `window.close()` した。開いた元のタブがあればそこへ戻る
    func pageRequestedClose(_ id: UUID) {
        closeTabWhereShown(id, returnTo: openers[id])
    }

    /// ページや WebKit が閉じるタブ：そのタブを表示しているウィンドウで閉じる（9.16）。今触っているウィンドウの選択で
    /// 次のタブを決めると、表示していたウィンドウが開いた元へ戻らず、何も選ばない表示になる
    func closeTabWhereShown(_ id: UUID, returnTo: UUID? = nil, remember: Bool = true) {
        guard let window = window(showing: id) ?? state.focusedWindowID else {
            closeTab(id, returnTo: returnTo, remember: remember)
            return
        }
        perform(in: window) { closeTab(id, returnTo: returnTo, remember: remember) }
    }

    /// 直前に見ていたタブ。なければ隣のタブ。それもなければなし（9.1）
    func nextSelection(afterClosing id: UUID, orderBefore: [UUID]) -> UUID? {
        let reachable = state.reachableTabIDs(in: activeSpace).subtracting([id])
        if let last = visited.last(where: { $0 != id && reachable.contains($0) }) {
            return last
        }
        let order = state.sidebarOrder(spaceID: state.activeSpaceID)
        guard let index = orderBefore.firstIndex(of: id) else { return order.first }
        // 下の隣、なければ上の隣
        let below = orderBefore[(index + 1)...].first { order.contains($0) }
        let above = orderBefore[..<index].last { order.contains($0) }
        return below ?? above
    }

    // MARK: - ページからの知らせ

    /// 一番上の枠の読み込みが確定した
    func pageCommitted(_ id: UUID, url: URL) {
        let url = url.storable
        guard state.tab(id)?.url != url else { return }
        state.updateTab(id) { $0.url = url }
        commit(.content)
    }

    func pageTitleChanged(_ id: UUID, title: String) {
        guard !title.isEmpty, state.tab(id)?.title != title else { return }
        state.updateTab(id) { $0.title = title }
        commit(.content)
    }

    /// ⌘L で今のタブに URL を開く
    func load(_ url: URL, inTab id: UUID) {
        // `javascript:` などは読み込まない（URLSchemePolicy。TabRuntime.load でも断る）
        guard URLSchemePolicy.isLoadable(url) else { return }
        state.updateTab(id) { $0.url = url.storable }
        onEvent?(.load(id, url))
        commit()
    }

    // MARK: - 部品

    var activeSpaceIndex: Int {
        state.spaces.firstIndex { $0.id == state.activeSpaceID } ?? 0
    }

    func commit(_ change: StateChange = .structure) {
        pruneSplits()
        reconcileWindows()
        stampReleasedTabs()
        persist?(state, change)
        onEvent?(.changed)
    }
}

// MARK: - ウィンドウ（9.16）

extension Browser {
    var focusedWindowID: UUID? { state.focusedWindowID }

    /// そのウィンドウの見え方
    func window(_ id: UUID) -> WindowState? { state.window(id) }

    /// 今のウィンドウを替える。それまでの今のウィンドウの見え方は一覧に残し、新しい方の見え方を今の値へ入れる。
    /// ウィンドウが前に来たときと、そのウィンドウで操作するときに呼ぶ
    func focusWindow(_ id: UUID) {
        guard id != state.focusedWindowID, let w = state.windows.firstIndex(where: { $0.id == id }) else { return }
        syncFocusedWindow()
        if let old = state.focusedWindowID { visitedByWindow[old] = visited }
        state.load(state.windows[w])
        state.focusedWindowID = id
        visited = visitedByWindow.removeValue(forKey: id) ?? []
        // 閉じたウィンドウの見え方が、ここで今の値から外れることがある
        stampReleasedTabs()
        persist?(state, .structure)
    }

    /// 新しいウィンドウを開いて、今のウィンドウにする。最後に使った Space を表示し、ほかのウィンドウのタブは選ばない。
    /// ウィンドウが 1 つもないとき（閉じたあとに Dock から開いたとき）は、最後のウィンドウの見え方をそのまま使う
    @discardableResult
    func openWindow(frame: String? = nil) -> UUID {
        syncFocusedWindow()
        let reopening = state.windows.isEmpty
        var window = state.newWindow(keepSelection: reopening)
        window.frame = frame
        if let old = state.focusedWindowID { visitedByWindow[old] = visited }
        if !reopening { visited = [] }
        state.windows.append(window)
        state.load(window)
        state.focusedWindowID = window.id
        claimDisplayedTabs()
        commit()
        return window.id
    }

    /// ウィンドウを閉じる。タブはすべてのウィンドウで共通なので閉じない。
    /// 今のウィンドウなら、その見え方は今の値に残る（次に開くウィンドウが、最後に使った Space を表示する）
    func closeWindow(_ id: UUID) {
        guard let w = state.windows.firstIndex(where: { $0.id == id }) else { return }
        if state.focusedWindowID == id {
            syncFocusedWindow()
            state.focusedWindowID = nil
        } else {
            visitedByWindow[id] = nil
        }
        state.windows.remove(at: w)
        display.windowClosed(id)
        commit()
    }

    /// ウィンドウの位置と大きさ（描き直しは要らないので、保存だけ頼む）
    func setWindowFrame(_ id: UUID, _ frame: String) {
        guard let w = state.windows.firstIndex(where: { $0.id == id }), state.windows[w].frame != frame else { return }
        state.windows[w].frame = frame
        persist?(state, .structure)
    }

    /// そのウィンドウで操作する。済んだら元の今のウィンドウへ戻す
    func perform<T>(in window: UUID, _ body: () -> T) -> T {
        guard window != state.focusedWindowID, state.windows.contains(where: { $0.id == window }) else { return body() }
        let previous = state.focusedWindowID
        focusWindow(window)
        defer { if let previous { focusWindow(previous) } }
        return body()
    }

    /// そのウィンドウが表示したいタブ：表示中の Space で選んでいるタブと、分割ならもう一方
    func wantedTabs(in window: UUID) -> [UUID] {
        guard let w = state.window(window), let selected = w.selectedTabID(in: w.activeSpaceID) else { return [] }
        if let split = w.split(in: w.activeSpaceID), split.contains(selected) { return [split.leftTabID, split.rightTabID] }
        return [selected]
    }

    /// どれかのウィンドウが表示したいタブ（自動アンロードで外さない。9.4）
    var displayedTabIDs: Set<UUID> {
        Set(state.windows.flatMap { wantedTabs(in: $0.id) })
    }

    func isDisplayed(_ tab: UUID) -> Bool {
        state.windows.contains { wantedTabs(in: $0.id).contains(tab) }
    }

    /// そのウィンドウにタブの Web 表示を載せてよいか（9.16。決まりは TabDisplay）
    func shows(_ tab: UUID, in window: UUID) -> Bool {
        display.shows(tab, in: window) { [unowned self] in wantedTabs(in: $0).contains(tab) }
    }

    /// そのタブを表示しているウィンドウ。載せているウィンドウを先に、なければ表示したいウィンドウ
    func window(showing tab: UUID) -> UUID? {
        display.owner(of: tab) { [unowned self] in wantedTabs(in: $0).contains(tab) }
            ?? state.windows.first { wantedTabs(in: $0.id).contains(tab) }?.id
    }

    /// 今のウィンドウが選んだタブを、そのウィンドウに載せる
    private func claimDisplayedTabs() {
        guard let focused = state.focusedWindowID else { return }
        for tab in wantedTabs(in: focused) { display.selected(tab, in: focused) }
    }

    /// 選んでいるか分割に入っているタブ：Space ごとの今の見え方（ウィンドウが 1 つもないときは、次に開くウィンドウが使う最後の見え方）と、
    /// すべてのウィンドウの見え方。自動アーカイブが移さないタブと同じ（archiveStaleTabs）
    private func currentlyHeldTabIDs() -> Set<UUID> {
        var held = Set<UUID>()
        for space in state.spaces {
            held.formUnion([space.selectedTabID, space.split?.leftTabID, space.split?.rightTabID].compactMap { $0 })
        }
        for window in state.windows {
            for view in window.spaces {
                held.formUnion([view.selectedTabID, view.split?.leftTabID, view.split?.rightTabID].compactMap { $0 })
            }
        }
        return held
    }

    /// 選んでいる・分割に入っている役から外れたタブに、外れた時刻を残す。selectTab を通らずに外れる道（ウィンドウを閉じた、
    /// 別の Space へ移した、分割を解いた・組み替えた、ほかの変更で分割が解けた）でも、外れたとたんに自動アーカイブされないようにする（9.5）
    private func stampReleasedTabs() {
        let held = currentlyHeldTabIDs()
        let released = heldTabIDs.subtracting(held)
        heldTabIDs = held
        guard !released.isEmpty else { return }
        let date = now()
        for id in released {
            state.updateTab(id) { $0.lastActiveAt = max($0.lastActiveAt, date) }
        }
    }

    private func syncFocusedWindow() {
        guard let focused = state.focusedWindowID, let w = state.windows.firstIndex(where: { $0.id == focused }) else { return }
        state.windows[w] = state.snapshot(of: state.windows[w])
    }

    /// 変更のあとで、ほかのウィンドウの見え方を共通の状態に合わせる。選んでいたタブがなくなったら（ほかのウィンドウで閉じた、など）、
    /// そのウィンドウは何も選ばない空の表示になる。隣のタブへは移らない（Arc と同じ。【実測 2026-12-03】）
    private func reconcileWindows() {
        syncFocusedWindow()
        for w in state.windows.indices where state.windows[w].id != state.focusedWindowID {
            let window = state.windows[w].normalized(in: state)
            if window != state.windows[w] { state.windows[w] = window }
        }
    }

    /// そのウィンドウで、タブの写しをクリックした：本物の Web 表示をそのウィンドウへ移す（9.16）
    func claim(_ tab: UUID, in window: UUID) {
        guard wantedTabs(in: window).contains(tab) else { return }
        display.selected(tab, in: window)
        onEvent?(.changed)
    }
}

// MARK: - Space（F-03、9.2）

extension Browser {
    @discardableResult
    func createSpace(name: String, color: String, profileID: UUID) -> UUID {
        let profileID = state.profile(profileID) != nil ? profileID : state.profiles[0].id
        let space = Space(id: UUID(), name: name, color: color, profileID: profileID, pinned: [], tabs: [], selectedTabID: nil, split: nil)
        state.spaces.insert(space, at: activeSpaceIndex + 1)
        state.activeSpaceID = space.id
        commit()
        return space.id
    }

    /// アイコンを付ける・外す（nil）
    func setSpaceIcon(_ id: UUID, _ icon: String?) {
        guard let s = state.spaces.firstIndex(where: { $0.id == id }) else { return }
        state.spaces[s].icon = icon
        commit()
    }

    /// プロファイルを変えたら、その Space のタブは新しいプロファイルで読み込み直す
    func updateSpace(_ id: UUID, name: String? = nil, color: String? = nil, theme: SpaceTheme? = nil, profileID: UUID? = nil) {
        guard let s = state.spaces.firstIndex(where: { $0.id == id }) else { return }
        if let name, !name.trimmingCharacters(in: .whitespaces).isEmpty { state.spaces[s].name = name }
        if let color { state.spaces[s].color = color }
        if let theme { state.spaces[s].theme = theme.sanitized }
        if let profileID, profileID != state.spaces[s].profileID, state.profile(profileID) != nil {
            let space = state.spaces[s]
            let ids = space.pinned.flatMap(\.allTabs).map(\.id) + space.tabs.map(\.id)
            state.spaces[s].profileID = profileID
            // 前のプロファイルのお気に入りを指していた選択と分割は外れる
            state = state.repaired()
            onEvent?(.discard(ids, removeSavedState: false))
        }
        commit()
    }

    /// Space とそのピン留めとタブを消す。最後の 1 つは消せない（確認は UI が出す）
    func deleteSpace(_ id: UUID) {
        guard state.spaces.count > 1, let s = state.spaces.firstIndex(where: { $0.id == id }) else { return }
        let space = state.spaces.remove(at: s)
        let ids = space.pinned.flatMap(\.allTabs).map(\.id) + space.tabs.map(\.id)
        visited.removeAll { ids.contains($0) }
        forget(ids)
        onEvent?(.discard(ids, removeSavedState: true))
        if state.activeSpaceID == id {
            state.activeSpaceID = state.spaces[min(s, state.spaces.count - 1)].id
        }
        commit()
    }

    /// 戻ったときは、その Space で最後に選んでいたタブを表示する
    func switchSpace(_ id: UUID) {
        guard id != state.activeSpaceID, state.space(id) != nil else { return }
        state.activeSpaceID = id
        // 移った先の Space で選んでいるタブも「使った」に数える（⌃Tab の並びは Space をまたぐ。9.18）
        if let selected = activeSpace.selectedTabID { noteVisited(selected) }
        commit()
    }

    /// 次・前の Space。端では止まる
    func switchSpace(offset: Int) {
        let next = activeSpaceIndex + offset
        guard state.spaces.indices.contains(next) else { return }
        switchSpace(state.spaces[next].id)
    }

    /// n 番目（1 始まり）
    func switchSpace(atIndex n: Int) {
        guard n >= 1, n <= state.spaces.count else { return }
        switchSpace(state.spaces[n - 1].id)
    }

    func moveSpace(_ id: UUID, to index: Int) {
        guard let from = state.spaces.firstIndex(where: { $0.id == id }) else { return }
        let space = state.spaces.remove(at: from)
        let to = max(0, min(from < index ? index - 1 : index, state.spaces.count))
        state.spaces.insert(space, at: to)
        commit()
    }
}

// MARK: - アーカイブ（F-12、9.5）

extension Browser {
    /// アーカイブを残す日数
    static let archiveDays: Double = 30

    func archive(_ tab: Tab, spaceID: UUID, closedByUser: Bool) {
        let date = now()
        state.archive.insert(ArchivedTab(url: tab.url, title: tab.customTitle ?? tab.title, spaceID: spaceID, archivedAt: date, closedByUser: closedByUser,
                                         profileID: state.space(spaceID)?.profileID), at: 0)
        let limit = date.addingTimeInterval(-Self.archiveDays * 24 * 3600)
        state.archive.removeAll { $0.archivedAt < limit }
        if state.archive.count > 1000 { state.archive.removeLast(state.archive.count - 1000) }
    }

    /// ⌘⇧T。閉じたものを新しい順に、元の Space の「タブ」の先頭へ戻す。元の Space がなければ今の Space へ
    @discardableResult
    func reopenClosedTab() -> UUID? {
        guard let index = state.archive.firstIndex(where: \.closedByUser) else { return nil }
        let entry = state.archive.remove(at: index)
        if entry.spaceID != state.activeSpaceID, state.space(entry.spaceID) != nil {
            state.activeSpaceID = entry.spaceID
        }
        let tab = Tab(id: UUID(), url: entry.url, title: entry.title, customTitle: nil, savedURL: nil, lastActiveAt: now())
        state.spaces[activeSpaceIndex].tabs.insert(tab, at: 0)
        selectTab(tab.id, notify: false)
        commit()
        return tab.id
    }

    var canReopenClosedTab: Bool { state.archive.contains(where: \.closedByUser) }

    /// ライブラリのアーカイブから戻す：アーカイブから外し、元の Space（なければ今の Space）の「タブ」の先頭に開いて選ぶ
    @discardableResult
    func restoreArchived(_ entry: ArchivedTab) -> UUID? {
        guard let index = state.archive.firstIndex(of: entry) else { return nil }
        state.archive.remove(at: index)
        if entry.spaceID != state.activeSpaceID, state.space(entry.spaceID) != nil {
            state.activeSpaceID = entry.spaceID
        }
        let tab = Tab(id: UUID(), url: entry.url, title: entry.title, customTitle: nil, savedURL: nil, lastActiveAt: now())
        state.spaces[activeSpaceIndex].tabs.insert(tab, at: 0)
        selectTab(tab.id, notify: false)
        commit()
        return tab.id
    }

    func deleteArchived(_ entry: ArchivedTab) {
        guard let index = state.archive.firstIndex(of: entry) else { return }
        state.archive.remove(at: index)
        commit()
    }

    /// 履歴を消したとき（7.4、9.5）：そのプロファイルで閉じたタブ（アーカイブ）と、サイトごとの拡大率を消す。
    /// どのプロファイルのものか分からないアーカイブ（元の Space を消した前の版の記録）も消す（ほかのプロファイルのものかもしれないが、残すと消したはずの URL が残る）
    func forgetBrowsing(profileID: UUID) {
        removeArchived(profileID: profileID)
        var hosts: [String] = []
        if let index = state.profiles.firstIndex(where: { $0.id == profileID }) {
            hosts = Array((state.profiles[index].zoom ?? [:]).keys)
            state.profiles[index].zoom = nil
        }
        commit()
        // 開いているタブの拡大率を戻してもらう
        for host in hosts { onEvent?(.zoomChanged(profileID: profileID, host: host)) }
    }

    /// そのプロファイルのアーカイブと、どのプロファイルのものか分からないアーカイブを外す
    private func removeArchived(profileID: UUID) {
        let state = state
        self.state.archive.removeAll { entry in
            let owner = state.profileID(ofArchived: entry)
            return owner == nil || owner == profileID
        }
    }

    /// 最後に表示してから設定の時間を過ぎた「タブ」をアーカイブへ移す。
    /// 表示中のタブ、分割の相手、`busy`（音や動画の再生中、カメラ・マイクの使用中）は移さない
    @discardableResult
    func archiveStaleTabs(busy: Set<UUID> = []) -> [UUID] {
        guard let hours = state.settings.archiveAfterHours, hours > 0 else { return [] }
        let limit = now().addingTimeInterval(-Double(hours) * 3600)
        var moved: [UUID] = []
        // どのウィンドウでも、Space ごとに選んでいるタブと分割は移さない（9.16）
        let windows = state.syncedWindows
        for s in state.spaces.indices {
            let space = state.spaces[s]
            // 今のウィンドウの見え方（ウィンドウが 1 つもないときは、次に開くウィンドウが使う最後の見え方）も守る
            var keep = busy.union([space.selectedTabID, space.split?.leftTabID, space.split?.rightTabID].compactMap { $0 })
            for window in windows {
                keep.formUnion([window.selectedTabID(in: space.id), window.split(in: space.id)?.leftTabID, window.split(in: space.id)?.rightTabID].compactMap { $0 })
            }
            let stale = space.tabs.filter { $0.lastActiveAt < limit && !keep.contains($0.id) }
            guard !stale.isEmpty else { continue }
            for tab in stale { archive(tab, spaceID: space.id, closedByUser: false) }
            let ids = Set(stale.map(\.id))
            state.spaces[s].tabs.removeAll { ids.contains($0.id) }
            moved += stale.map(\.id)
        }
        guard !moved.isEmpty else { return [] }
        forget(moved)
        visited.removeAll { moved.contains($0) }
        onEvent?(.discard(moved, removeSavedState: true))
        commit()
        return moved
    }
}

// MARK: - Arc からの取り込み（9.12）

extension Browser {
    /// 追加だけを行う。既存の Space や項目は変えない。
    /// Arc の既定のプロファイルは先頭のプロファイルへ、ほかは表示名（なければフォルダ名）と同じ名前のプロファイルへ（なければ作る）。
    /// 前に取り込んだ Space（Arc の ID が同じ）は飛ばすので、何度取り込んでも重ならない。お気に入りは同じ URL を足さない
    /// - Parameter includeToday: ピン留めしていないタブ（今日のタブ）も、その Space のタブとして取り込む
    /// - Returns: 作った Space
    @discardableResult
    func importArc(_ result: ArcImport.Result, includeToday: Bool = true) -> [UUID] {
        let date = now()
        func tab(_ url: URL, _ title: String, _ customTitle: String?) -> Tab {
            Tab(id: UUID(), url: url.storable, title: title, customTitle: customTitle, savedURL: url.storable, lastActiveAt: date)
        }
        func nodes(_ items: [ArcImport.Item]) -> [Node] {
            items.map { item in
                switch item.kind {
                case .tab(let url, let title, let customTitle): .tab(tab(url, title, customTitle))
                case .folder(let name, let children): .folder(Folder(id: UUID(), name: name, isOpen: false, children: nodes(children)))
                }
            }
        }
        var created: [UUID] = []
        for space in result.spaces where !alreadyImported(space) {
            // 今日のタブは開いているタブなので、保存した URL は持たない（ページを移ると URL が変わる）。
            // 取り込んだ時刻を最後に使った時刻にして、取り込んだとたんに自動アーカイブされないようにする
            let today: [Tab] = includeToday ? space.today.compactMap { item in
                guard case .tab(let url, let title, let customTitle) = item.kind else { return nil }
                return Tab(id: UUID(), url: url.storable, title: title, customTitle: customTitle, savedURL: nil, lastActiveAt: date)
            } : []
            var new = Space(id: UUID(), name: space.name, color: space.color, profileID: arcProfileID(space.profile, in: result),
                            pinned: nodes(space.pinned), tabs: today, selectedTabID: nil, split: nil)
            new.theme = space.theme
            new.icon = space.icon
            new.arcID = space.arcID
            state.spaces.append(new)
            created.append(new.id)
        }
        for (profile, items) in result.favorites.sorted(by: { ($0.key ?? "") < ($1.key ?? "") }) {
            let id = arcProfileID(profile, in: result)
            guard let p = state.profiles.firstIndex(where: { $0.id == id }) else { continue }
            for item in items {
                guard case .tab(let url, let title, let customTitle) = item.kind,
                      !state.profiles[p].favorites.contains(where: { $0.savedURL == url.storable || $0.savedURL == url }) else { continue }
                state.profiles[p].favorites.append(tab(url, title, customTitle))
            }
        }
        if let first = created.first { state.activeSpaceID = first }
        commit()
        return created
    }

    /// 前に取り込んだ Space か（Arc の Space の ID で見る）
    func alreadyImported(_ space: ArcImport.ImportedSpace) -> Bool {
        guard let arcID = space.arcID else { return false }
        return state.spaces.contains { $0.arcID == arcID }
    }

    /// Arc のプロファイル（nil は既定）に当たる Vamos のプロファイル。なければ作る（取り込みの中から呼ぶ）
    @discardableResult
    func arcProfileID(_ profile: String?, in result: ArcImport.Result) -> UUID {
        guard let profile else { return state.profiles[0].id }
        let name = result.displayName(profile)
        if let id = state.profiles.first(where: { $0.name == name })?.id { return id }
        let new = Profile(id: UUID(), name: name, dataStoreID: UUID(), favorites: [])
        state.profiles.append(new)
        return new.id
    }

    /// 取り込んだあと、Arc のプロファイルのフォルダ名（`Default`・`Profile 3`）→ Vamos のプロファイル。履歴を混ぜる先
    func arcProfileDirectories(_ result: ArcImport.Result) -> [String: UUID] {
        var map: [String: UUID] = ["Default": state.profiles[0].id]
        for profile in result.customProfiles {
            if let id = state.profiles.first(where: { $0.name == result.displayName(profile) })?.id { map[profile] = id }
        }
        return map
    }
}

// MARK: - Chrome からの取り込み（9.12）

extension Browser {
    /// Chrome のプロファイルごとに Space を 1 つ足す（追加だけ。既存は変えない）。色はプロファイルのテーマカラー、
    /// ピン留めはブックマーク（`ChromeImport.ImportedProfile.pinned`）。既定のプロファイル（`Default`）は先頭のプロファイルへ、
    /// ほかは表示名と同じ名前のプロファイルへ（なければ作る）。拡大率は、まだ覚えていないサイトだけ足す。
    /// 前に取り込んだプロファイル（`chrome:<フォルダ名>`）は飛ばす
    /// - Returns: 作った Space
    @discardableResult
    func importChrome(_ result: ChromeImport.Result) -> [UUID] {
        let date = now()
        func nodes(_ items: [ChromeImport.Item]) -> [Node] {
            items.map { item in
                switch item.kind {
                case .tab(let url, let title, let customTitle):
                    .tab(Tab(id: UUID(), url: url.storable, title: title, customTitle: customTitle, savedURL: url.storable, lastActiveAt: date))
                case .folder(let name, let children): .folder(Folder(id: UUID(), name: name, isOpen: false, children: nodes(children)))
                }
            }
        }
        var created: [UUID] = []
        for profile in result.profiles where !alreadyImported(profile) {
            let profileID = chromeProfileID(profile)
            let name = result.profiles.count == 1 ? "Chrome" : profile.name
            var space = Space(id: UUID(), name: name, color: profile.color ?? ArcImport.fallbackColor, profileID: profileID,
                              pinned: nodes(profile.pinned), tabs: [], selectedTabID: nil, split: nil)
            space.arcID = Self.chromeImportID(profile)
            state.spaces.append(space)
            created.append(space.id)
            if let p = state.profiles.firstIndex(where: { $0.id == profileID }), !profile.zoom.isEmpty {
                var zoom = state.profiles[p].zoom ?? [:]
                for (host, value) in profile.zoom where zoom[host] == nil { zoom[host] = value }
                state.profiles[p].zoom = zoom.isEmpty ? nil : zoom
            }
        }
        if let first = created.first { state.activeSpaceID = first }
        commit()
        return created
    }

    /// 取り込んだ Space に残す印（Arc の ID と同じ欄。Arc の ID は UUID なので重ならない）
    static func chromeImportID(_ profile: ChromeImport.ImportedProfile) -> String { "chrome:" + profile.directory }

    func alreadyImported(_ profile: ChromeImport.ImportedProfile) -> Bool {
        state.spaces.contains { $0.arcID == Self.chromeImportID(profile) }
    }

    /// Chrome のプロファイルに当たる Vamos のプロファイル。`Default` は先頭、ほかは同じ名前のもの（なければ作る）
    @discardableResult
    func chromeProfileID(_ profile: ChromeImport.ImportedProfile) -> UUID {
        if profile.directory == "Default" { return state.profiles[0].id }
        if let id = state.profiles.first(where: { $0.name == profile.name })?.id { return id }
        let new = Profile(id: UUID(), name: profile.name, dataStoreID: UUID(), favorites: [])
        state.profiles.append(new)
        return new.id
    }
}

// MARK: - プロファイル（9.2）

extension Browser {
    @discardableResult
    func createProfile(name: String) -> UUID {
        let profile = Profile(id: UUID(), name: name, dataStoreID: UUID(), favorites: [])
        state.profiles.append(profile)
        commit()
        return profile.id
    }

    func renameProfile(_ id: UUID, name: String) {
        guard let p = state.profiles.firstIndex(where: { $0.id == id }), !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        state.profiles[p].name = name
        commit()
    }

    /// 使っている Space がないときだけ消せる。最後の 1 つは消せない
    func canDeleteProfile(_ id: UUID) -> Bool {
        state.profiles.count > 1 && !state.spaces.contains { $0.profileID == id }
    }

    /// WebView をすべて破棄 → データストアの削除を頼む。失敗しても削除待ちとして残り、次回の起動直後にやり直す
    func deleteProfile(_ id: UUID) {
        guard canDeleteProfile(id), let p = state.profiles.firstIndex(where: { $0.id == id }) else { return }
        let profile = state.profiles.remove(at: p)
        state.permissions.removeAll { $0.profileID == id }
        // そのプロファイルで閉じたタブ（7.4）
        removeArchived(profileID: id)
        state.pendingStoreRemovals.append(profile.dataStoreID)
        forget(profile.favorites.map(\.id))
        onEvent?(.discard(profile.favorites.map(\.id), removeSavedState: true))
        onEvent?(.removeDataStore(profile.dataStoreID))
        onEvent?(.profileRemoved(id))
        commit()
    }

    // MARK: サイトの権限（9.9）

    enum PermissionAnswer: Equatable { case allow, deny, ask }

    /// 求められた種類がすべて許可済みなら許す。1 つでも断っていれば断る。それ以外は聞く
    func permission(profileID: UUID, origin: String, kinds: [SitePermission.Kind]) -> PermissionAnswer {
        guard !kinds.isEmpty else { return .deny }
        let stored = kinds.map { kind in
            state.permissions.first { $0.profileID == profileID && $0.origin == origin && $0.kind == kind }?.decision
        }
        if stored.contains(.deny) { return .deny }
        if stored.allSatisfy({ $0 == .allow }) { return .allow }
        return .ask
    }

    func setPermission(profileID: UUID, origin: String, kinds: [SitePermission.Kind], decision: SitePermission.Decision) {
        guard state.profile(profileID) != nil else { return }
        state.permissions.removeAll { $0.profileID == profileID && $0.origin == origin && kinds.contains($0.kind) }
        state.permissions += kinds.map { SitePermission(profileID: profileID, origin: origin, kind: $0, decision: decision) }
        commit()
    }

    /// 取り消す。次に求められたとき、また聞く
    func removePermission(id: String) {
        state.permissions.removeAll { $0.id == id }
        commit()
    }

    // MARK: 広告ブロックの例外（9.10）

    /// そのサイトで広告ブロックを切る・入れる。切ったら true
    @discardableResult
    func toggleBlockerException(host: String?) -> Bool {
        guard let host = ContentBlocker.exceptionHost(host) else { return false }
        if ContentBlocker.isException(host, in: state.blockerExceptions) {
            state.blockerExceptions.removeAll { host == $0 || host.hasSuffix("." + $0) }
            commit()
            onEvent?(.blockerExceptionsChanged)
            return false
        }
        state.blockerExceptions.append(host)
        state.blockerExceptions.sort()
        commit()
        onEvent?(.blockerExceptionsChanged)
        return true
    }

    func removeBlockerException(_ host: String) {
        state.blockerExceptions.removeAll { $0 == host }
        commit()
        onEvent?(.blockerExceptionsChanged)
    }

    // MARK: サイトごとの拡大率（9.0）

    /// そのプロファイルで、そのサイトに当てる拡大率。なければ 1
    func zoom(profileID: UUID, url: URL?) -> Double {
        guard let key = SiteZoom.key(for: url) else { return 1 }
        if let value = transientZoom[profileID]?[key] { return value }
        return state.zoom(profileID: profileID, url: url)
    }

    /// サイトの拡大率を覚える（1 なら忘れる）。`persist` が false か、state にないプロファイルなら、保存せずメモリだけに置く
    /// （プライベートのウィンドウはこちらを使う）。覚えたら、そのサイトを開いているタブに当て直してもらう
    func setZoom(_ value: Double, profileID: UUID, host: String, persist: Bool = true) {
        guard SiteZoom.isValid(value), !host.isEmpty else { return }
        let index = state.profiles.firstIndex { $0.id == profileID }
        if persist, let index {
            var zoom = state.profiles[index].zoom ?? [:]
            if SiteZoom.isDefault(value) { zoom[host] = nil } else { zoom[host] = value }
            guard zoom != (state.profiles[index].zoom ?? [:]) else {
                onEvent?(.zoomChanged(profileID: profileID, host: host))
                return
            }
            transientZoom[profileID]?[host] = nil
            state.profiles[index].zoom = zoom.isEmpty ? nil : zoom
            commit()
        } else {
            if SiteZoom.isDefault(value) { transientZoom[profileID]?[host] = nil } else { transientZoom[profileID, default: [:]][host] = value }
        }
        onEvent?(.zoomChanged(profileID: profileID, host: host))
    }

    /// 設定から：そのサイトの拡大率を忘れる
    func removeZoom(profileID: UUID, host: String) {
        setZoom(1, profileID: profileID, host: host)
    }

    func dataStoreRemoved(_ dataStoreID: UUID) {
        state.pendingStoreRemovals.removeAll { $0 == dataStoreID }
        commit()
    }
}

// MARK: - 項目の整理（9.1）

extension Browser {
    /// 項目を置く先。index は置く前の並びでの位置（ドラッグで落とした位置）
    enum Destination: Equatable {
        /// 今の Space のプロファイルのお気に入り
        case favorites(index: Int)
        /// 今の Space のピン留め。`parent` はフォルダ
        case pinned(parent: UUID?, index: Int)
        /// 今の Space のタブ
        case tabs(index: Int)
        /// 別の Space。タブはその「タブ」の先頭へ、ほかはピン留めの末尾へ
        case space(UUID)
    }

    /// 並べ替え、区分の移動、フォルダへの出し入れ、別の Space への移動
    func move(_ id: UUID, to destination: Destination) {
        let space = activeSpace
        let sourcePlace = state.place(of: id)
        let isFolder = space.pinned.folder(id) != nil
        guard sourcePlace != nil || isFolder else { return }
        // フォルダはピン留めか別の Space にだけ置ける。自分の中へは入れない
        if isFolder {
            switch destination {
            case .pinned(let parent?, _):
                if parent == id || space.pinned.folder(id)?.children.contains(id: parent) == true { return }
                // 入れ子の上限を超えるところへは入れない
                let height = 1 + (space.pinned.folder(id)?.children.folderDepth ?? 0)
                if let level = space.pinned.folderLevel(of: parent), level + height > Folder.maxDepth { return }
            case .pinned, .space: break
            default: return
            }
        }
        if case .space(let target) = destination, target == space.id { return }
        // 置けない先なら、取り除く前にやめる（取り除いてから置けないと、項目を失う）
        switch destination {
        case .space(let target):
            guard state.space(target) != nil else { return }
        case .favorites:
            guard !isFolder, state.profile(space.profileID) != nil else { return }
        default: break
        }
        let fromProfile = isFolder ? space.profileID : state.profileID(ofTab: id)
        let movedTabIDs = isFolder ? (space.pinned.folder(id).map { Node.folder($0).allTabs.map(\.id) } ?? []) : [id]

        // 取り除く。同じ並びの中で後ろへ動かすときは、取り除いた分だけ位置を詰める
        var adjust = 0
        let node: Node
        if isFolder {
            if case .pinned(let parent, let index) = destination, let (p, i) = pinnedPosition(id), p == parent, i < index { adjust = 1 }
            guard let removed = state.spaces[activeSpaceIndex].pinned.removeNode(id) else { return }
            node = removed
        } else {
            guard let tab = state.tab(id) else { return }
            switch (sourcePlace, destination) {
            case (.favorite(let pid)?, .favorites(let index)) where pid == space.profileID:
                if let i = state.profile(pid)?.favorites.firstIndex(where: { $0.id == id }), i < index { adjust = 1 }
            case (.tab?, .tabs(let index)):
                if let i = space.tabs.firstIndex(where: { $0.id == id }), i < index { adjust = 1 }
            case (.pinned?, .pinned(let parent, let index)):
                if let (p, i) = pinnedPosition(id), p == parent, i < index { adjust = 1 }
            default: break
            }
            removeTab(id)
            node = .tab(tab)
        }

        // 置く
        let s = activeSpaceIndex
        var toProfile = space.profileID
        switch destination {
        case .favorites(let index):
            guard case .tab(var tab) = node, let p = state.profiles.firstIndex(where: { $0.id == space.profileID }) else { return }
            tab.savedURL = tab.savedURL ?? tab.url
            state.profiles[p].favorites.insert(tab, at: max(0, min(index - adjust, state.profiles[p].favorites.count)))
        case .pinned(let parent, let index):
            var node = node
            if case .tab(var tab) = node { tab.savedURL = tab.savedURL ?? tab.url; node = .tab(tab) }
            if !state.spaces[s].pinned.insertNode(node, parent: parent, at: index - adjust) {
                state.spaces[s].pinned.append(node)
            }
        case .tabs(let index):
            guard case .tab(var tab) = node else { return }
            tab.savedURL = nil
            // ピン留めやお気に入りから「タブ」へ出したものは、今出した時刻から自動アーカイブの時間を数える（9.5）
            if case .tab? = sourcePlace {} else { tab.lastActiveAt = max(tab.lastActiveAt, now()) }
            state.spaces[s].tabs.insert(tab, at: max(0, min(index - adjust, state.spaces[s].tabs.count)))
        case .space(let target):
            guard let t = state.spaces.firstIndex(where: { $0.id == target }) else { return }
            toProfile = state.spaces[t].profileID
            if case .tab(var tab) = node, sourcePlace.map({ !$0.isSaved }) ?? false {
                tab.savedURL = nil
                // 移した先では選ばれずに並ぶので、移した時刻から自動アーカイブの時間を数える（9.5）
                tab.lastActiveAt = max(tab.lastActiveAt, now())
                state.spaces[t].tabs.insert(tab, at: 0)
            } else {
                var node = node
                if case .tab(var tab) = node { tab.savedURL = tab.savedURL ?? tab.url; node = .tab(tab) }
                state.spaces[t].pinned.append(node)
            }
            // 別の Space へ移したタブは、今の Space の選択と分割から外す
            if let selected = state.spaces[s].selectedTabID, movedTabIDs.contains(selected) {
                state.spaces[s].selectedTabID = nil
                if let next = visited.last(where: { state.reachableTabIDs(in: activeSpace).contains($0) }) {
                    selectTab(next, notify: false)
                }
            }
            visited.removeAll { movedTabIDs.contains($0) }
        }
        // 分割の条件（9.13）と選択の行き先を直す
        state = state.repaired()
        // プロファイルの違う所へ移したタブは、移動先のプロファイルで読み込み直す
        if fromProfile != toProfile {
            onEvent?(.discard(movedTabIDs, removeSavedState: false))
        }
        commit()
    }

    /// ⌘D：タブをピン留めの末尾へ、ピン留めをタブの先頭へ。お気に入りには効かない
    func togglePin(_ id: UUID) {
        switch state.place(of: id) {
        case .tab?: move(id, to: .pinned(parent: nil, index: activeSpace.pinned.count))
        case .pinned?: move(id, to: .tabs(index: 0))
        default: break
        }
    }

    func togglePinSelected() {
        guard let id = selectedTabID else { return }
        togglePin(id)
    }

    /// サイドバーでの名前の変更。空なら元の題名に戻す
    func rename(_ id: UUID, to name: String) {
        let name = name.trimmingCharacters(in: .whitespaces)
        if state.spaces[activeSpaceIndex].pinned.updateFolder(id, { if !name.isEmpty { $0.name = name } }) {
            return commit()
        }
        state.updateTab(id) { $0.customTitle = name.isEmpty ? nil : name }
        commit()
    }

    /// 「登録したページに戻る」
    func returnToSaved(_ id: UUID) {
        guard let saved = state.tab(id)?.savedURL else { return }
        load(saved, inTab: id)
    }

    /// 「今のページを登録し直す」
    func saveCurrentURL(_ id: UUID) {
        guard state.place(of: id)?.isSaved == true else { return }
        state.updateTab(id) { $0.savedURL = $0.url }
        commit()
    }

    /// お気に入りとピン留めの「削除」。アーカイブには入れない
    func deleteItem(_ id: UUID) {
        guard state.place(of: id)?.isSaved == true else { return }
        let wasSelected = selectedTabID == id
        let orderBefore = state.sidebarOrder(spaceID: state.activeSpaceID)
        removeTab(id)
        visited.removeAll { $0 == id }
        forget([id])
        onEvent?(.discard([id], removeSavedState: true))
        state = state.repaired()
        if wasSelected, let next = nextSelection(afterClosing: id, orderBefore: orderBefore) {
            selectTab(next, notify: false)
        }
        commit()
    }

    @discardableResult
    func createFolder(name: String = String(localized: "新しいフォルダ"), parent: UUID? = nil) -> UUID {
        let folder = Folder(id: UUID(), name: name, isOpen: true, children: [])
        // 入れ子の上限に達したフォルダの中には作らず、同じ階層に作る
        var parent = parent
        if let p = parent, let level = activeSpace.pinned.folderLevel(of: p), level >= Folder.maxDepth {
            parent = activeSpace.pinned.parentFolder(of: p)
        }
        if !state.spaces[activeSpaceIndex].pinned.insertNode(.folder(folder), parent: parent, at: Int.max) {
            state.spaces[activeSpaceIndex].pinned.append(.folder(folder))
        }
        commit()
        return folder.id
    }

    func setFolderOpen(_ id: UUID, _ isOpen: Bool) {
        guard state.spaces[activeSpaceIndex].pinned.updateFolder(id, { $0.isOpen = isOpen }) else { return }
        commit()
    }

    /// フォルダを削除すると、中身は 1 つ上の階層へ出る
    func deleteFolder(_ id: UUID) {
        guard state.spaces[activeSpaceIndex].pinned.dissolveFolder(id) else { return }
        commit()
    }

    func setSidebarPinned(_ pinned: Bool) {
        state.settings.sidebarPinned = pinned
        commit()
    }

    func setURLBarMode(_ mode: URLBarMode) {
        state.settings.urlBar = mode
        commit()
    }

    func setSidebarWidth(_ width: Double) {
        state.settings.sidebarWidth = min(400, max(200, width))
        commit()
    }

    func updateSettings(_ body: (inout Settings) -> Void) {
        body(&state.settings)
        commit()
    }

    // MARK: 部品

    /// どこにあるタブでも取り除く（選択は repaired() で外れる）
    private func removeTab(_ id: UUID) {
        for p in state.profiles.indices { state.profiles[p].favorites.removeAll { $0.id == id } }
        for s in state.spaces.indices {
            state.spaces[s].tabs.removeAll { $0.id == id }
            _ = state.spaces[s].pinned.removeNode(id)
        }
    }

    /// 今の Space のピン留めの中での（親フォルダ、位置）
    private func pinnedPosition(_ id: UUID) -> (UUID?, Int)? {
        func find(_ nodes: [Node], parent: UUID?) -> (UUID?, Int)? {
            for (i, node) in nodes.enumerated() {
                if node.id == id { return (parent, i) }
                if case .folder(let folder) = node, let found = find(folder.children, parent: folder.id) { return found }
            }
            return nil
        }
        return find(activeSpace.pinned, parent: nil)
    }
}

// MARK: - 分割（F-20、9.13）

extension Split {
    func contains(_ id: UUID) -> Bool { leftTabID == id || rightTabID == id }
    func other(_ id: UUID) -> UUID? { leftTabID == id ? rightTabID : rightTabID == id ? leftTabID : nil }
    func side(of id: UUID) -> Side? { leftTabID == id ? .left : rightTabID == id ? .right : nil }
}

extension Browser {
    /// 今表示している分割（選んでいるタブがその組に入っているときだけ）
    var displayedSplit: Split? {
        guard let split = activeSpace.split, let selected = selectedTabID, split.contains(selected) else { return nil }
        return split
    }

    /// 2 つのタブを左右に並べる。Space ごとに 1 組までで、前の組は解ける。右側を操作の対象にして表示する
    @discardableResult
    func makeSplit(left: UUID, right: UUID) -> Bool {
        let reachable = state.reachableTabIDs(in: activeSpace)
        guard left != right, reachable.contains(left), reachable.contains(right) else { return false }
        let ratio = activeSpace.split?.ratio ?? 0.5
        state.spaces[activeSpaceIndex].split = Split(leftTabID: left, rightTabID: right, ratio: ratio, activeSide: .right)
        selectTab(right, notify: false)
        claimDisplayedTabs()
        onEvent?(.preload(left))
        commit()
        return true
    }

    /// ⌃⇧=：今のタブを右に、直前に見ていたタブを左に並べる
    @discardableResult
    func splitWithPrevious() -> Bool {
        guard let current = selectedTabID else { return false }
        let reachable = state.reachableTabIDs(in: activeSpace)
        guard let previous = visited.last(where: { $0 != current && reachable.contains($0) }) else { return false }
        return makeSplit(left: previous, right: current)
    }

    /// ⌃⇧−：両方を残して分割だけを解く。対象の側を全幅で出す
    func unsplit() {
        guard activeSpace.split != nil else { return }
        state.spaces[activeSpaceIndex].split = nil
        commit()
    }

    /// 仕切りを動かした（左の幅の割合）
    func setSplitRatio(_ ratio: Double) {
        guard activeSpace.split != nil else { return }
        state.spaces[activeSpaceIndex].split?.ratio = min(0.8, max(0.2, ratio))
        commit()
    }

    /// 組のタブが Space から外れたら（別の Space へ移した、閉じた）解く
    func pruneSplits() {
        for index in state.spaces.indices {
            guard let split = state.spaces[index].split else { continue }
            let reachable = state.reachableTabIDs(in: state.spaces[index])
            if split.leftTabID == split.rightTabID || !reachable.contains(split.leftTabID) || !reachable.contains(split.rightTabID) {
                state.spaces[index].split = nil
            }
        }
    }
}
