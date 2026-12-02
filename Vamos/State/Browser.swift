import Foundation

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
    }

    private(set) var state: BrowserState
    var onEvent: ((Event) -> Void)?
    /// 状態が変わるたびに保存を頼む先（StateStore.scheduleSave）
    var persist: ((BrowserState) -> Void)?
    /// テストで時刻を固定するため
    var now: () -> Date = Date.init

    /// ページが開いたタブ → 開いた元のタブ。`window.close()` で戻る先（保存しない）
    private var openers: [UUID: UUID] = [:]
    /// 選んだ順（新しいものが末尾）。「直前に見ていたタブ」に使う（保存しない）
    private var visited: [UUID] = []

    init(state: BrowserState) {
        self.state = state.repaired()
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
    @discardableResult
    func openTab(id: UUID = UUID(), url: URL, origin: Origin, select: Bool) -> UUID {
        let tab = Tab(id: id, url: url, title: url.host() ?? url.absoluteString, customTitle: nil, savedURL: nil, lastActiveAt: now())
        let spaceIndex = activeSpaceIndex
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

    // MARK: - 選択

    func selectTab(_ id: UUID) {
        selectTab(id, notify: true)
    }

    private func selectTab(_ id: UUID, notify: Bool) {
        guard state.reachableTabIDs(in: activeSpace).contains(id) else { return }
        let date = now()
        // 離れる側にも時刻を残す。「直前に見ていたタブ」と自動アーカイブの判定に使う
        if let previous = selectedTabID, previous != id {
            state.updateTab(previous) { $0.lastActiveAt = date }
        }
        state.updateTab(id) { $0.lastActiveAt = date }
        state.spaces[activeSpaceIndex].selectedTabID = id
        visited.removeAll { $0 == id }
        visited.append(id)
        if visited.count > 100 { visited.removeFirst(visited.count - 100) }
        if notify { commit() }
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
    func closeTab(_ id: UUID, returnTo: UUID? = nil) {
        guard let place = state.place(of: id), let tab = state.tab(id) else { return }
        let wasSelected = selectedTabID == id
        let orderBefore = state.sidebarOrder(spaceID: state.activeSpaceID)
        if place.isSaved {
            state.updateTab(id) { tab in
                if let saved = tab.savedURL { tab.url = saved }
            }
        } else if case .tab(let spaceID) = place, let s = state.spaces.firstIndex(where: { $0.id == spaceID }) {
            state.spaces[s].tabs.removeAll { $0.id == id }
            state.archive.insert(ArchivedTab(url: tab.url, title: tab.title, spaceID: spaceID, archivedAt: now(), closedByUser: true), at: 0)
            if state.spaces[s].selectedTabID == id { state.spaces[s].selectedTabID = nil }
            if let split = state.spaces[s].split, split.leftTabID == id || split.rightTabID == id {
                state.spaces[s].split = nil
            }
        }
        openers[id] = nil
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

    /// ページが `window.close()` した。開いた元のタブがあればそこへ戻る
    func pageRequestedClose(_ id: UUID) {
        closeTab(id, returnTo: openers[id])
    }

    /// 直前に見ていたタブ。なければ隣のタブ。それもなければなし（9.1）
    private func nextSelection(afterClosing id: UUID, orderBefore: [UUID]) -> UUID? {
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
        guard state.tab(id)?.url != url else { return }
        state.updateTab(id) { $0.url = url }
        commit()
    }

    func pageTitleChanged(_ id: UUID, title: String) {
        guard !title.isEmpty, state.tab(id)?.title != title else { return }
        state.updateTab(id) { $0.title = title }
        commit()
    }

    /// ⌘L で今のタブに URL を開く
    func load(_ url: URL, inTab id: UUID) {
        state.updateTab(id) { $0.url = url }
        onEvent?(.load(id, url))
        commit()
    }

    // MARK: - 部品

    private var activeSpaceIndex: Int {
        state.spaces.firstIndex { $0.id == state.activeSpaceID } ?? 0
    }

    private func commit() {
        persist?(state)
        onEvent?(.changed)
    }
}
