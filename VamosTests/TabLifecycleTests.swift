import Foundation
import Testing
@testable import Vamos

/// 自動アーカイブ・Space の削除・タブを閉じるときの、状態の整合（9.1、9.5、9.13）
@MainActor
struct TabLifecycleTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    /// 設定の 12 時間を過ぎた時刻
    var old: Date { t0 - 13 * 3600 }

    private func tab(_ host: String, at date: Date, saved: Bool = false) -> Tab {
        let url = URL(string: "https://\(host)/")!
        return Tab(id: UUID(), url: url, title: host, customTitle: nil, savedURL: saved ? url : nil, lastActiveAt: date)
    }

    private func space(_ name: String, profileID: UUID, pinned: [Node] = [], tabs: [Tab] = [], selected: UUID? = nil, split: Split? = nil) -> Space {
        Space(id: UUID(), name: name, color: "#a493e0", profileID: profileID, pinned: pinned, tabs: tabs, selectedTabID: selected, split: split)
    }

    final class Box { var events: [Browser.Event] = [] }

    private func browser(_ state: BrowserState) -> (Browser, Box) {
        let b = Browser(state: state)
        let box = Box()
        b.onEvent = { box.events.append($0) }
        b.now = { [t0] in t0 }
        return (b, box)
    }

    /// 状態が修復の必要のない形のままか（選択と分割が実在のタブを指す）
    private func isConsistent(_ b: Browser) -> Bool {
        b.state == b.state.repaired()
    }

    // MARK: 自動アーカイブ

    @Test func 自動アーカイブはすべてのSpaceで選択中と分割とピン留めとお気に入りを残す() throws {
        var state = BrowserState.initial()
        let profileID = state.profiles[0].id
        let fav = tab("fav", at: old, saved: true)
        state.profiles[0].favorites = [fav]
        // 今の Space：選んでいる古いタブ、古いタブ、新しいタブ、古いピン留め（フォルダの中を含む）
        let a1 = tab("a1", at: old), a2 = tab("a2", at: old), a3 = tab("a3", at: t0 - 60)
        let pin = tab("pin", at: old, saved: true), inFolder = tab("folder", at: old, saved: true)
        state.spaces[0].pinned = [.tab(pin), .folder(Folder(id: UUID(), name: "f", isOpen: false, children: [.tab(inFolder)]))]
        state.spaces[0].tabs = [a1, a2, a3]
        state.spaces[0].selectedTabID = a1.id
        // 裏の Space：古いタブ 2 つの分割、古いタブ
        let b1 = tab("b1", at: old), b2 = tab("b2", at: old), b3 = tab("b3", at: old)
        let back = space("B", profileID: profileID, tabs: [b1, b2, b3], selected: b2.id,
                         split: Split(leftTabID: b1.id, rightTabID: b2.id, ratio: 0.5, activeSide: .right))
        // 選択のない Space
        let c1 = tab("c1", at: old)
        let none = space("C", profileID: profileID, tabs: [c1])
        state.spaces += [back, none]
        let (b, box) = browser(state)

        let moved = b.archiveStaleTabs()
        #expect(Set(moved) == [a2.id, b3.id, c1.id])
        #expect(b.state.spaces[0].tabs.map(\.id) == [a1.id, a3.id])
        #expect(b.state.spaces[1].tabs.map(\.id) == [b1.id, b2.id])
        #expect(b.state.spaces[1].split?.leftTabID == b1.id && b.state.spaces[1].split?.rightTabID == b2.id)
        #expect(b.state.spaces[1].selectedTabID == b2.id)
        #expect(b.state.spaces[2].tabs.isEmpty)
        #expect(b.state.tab(pin.id) != nil && b.state.tab(inFolder.id) != nil && b.state.tab(fav.id) != nil)
        #expect(b.selectedTabID == a1.id)
        #expect(box.events.contains(.discard(moved, removeSavedState: true)))
        #expect(isConsistent(b))

        // 移したものはすべてアーカイブにあり、元の Space へ戻せる
        let entries = b.state.archive
        #expect(entries.count == 3)
        #expect(entries.allSatisfy { !$0.closedByUser })
        for (host, spaceID) in [("a2", state.spaces[0].id), ("b3", back.id), ("c1", none.id)] {
            let entry = try #require(b.state.archive.first { $0.url.host() == host })
            #expect(entry.spaceID == spaceID)
            let restored = try #require(b.restoreArchived(entry))
            #expect(b.activeSpace.id == spaceID)
            #expect(b.activeSpace.tabs.first?.id == restored)
            #expect(b.selectedTabID == restored)
            #expect(b.selectedTab?.url.host() == host)
            #expect(isConsistent(b))
        }
        #expect(b.state.archive.isEmpty)
    }

    @Test func 自動アーカイブは使用中のタブを残し_何度呼んでも同じ() {
        var state = BrowserState.initial()
        let call = tab("call", at: old), stale = tab("stale", at: old)
        state.spaces[0].tabs = [call, stale]
        let (b, _) = browser(state)
        #expect(b.archiveStaleTabs(busy: [call.id]) == [stale.id])
        #expect(b.archiveStaleTabs(busy: [call.id]).isEmpty)
        #expect(b.state.archive.count == 1)
        #expect(b.activeSpace.tabs.map(\.id) == [call.id])
    }

    // MARK: Space の削除

    /// 確認のあと、ピン留めもタブも消える（9.2）。選択が消えたものを指さず、裏の Space の選択と分割はそのまま
    @Test func 今のSpaceを消すとピン留めとタブを破棄し_残るSpaceの選択と分割は保つ() {
        var state = BrowserState.initial()
        let profileID = state.profiles[0].id
        let fav = tab("fav", at: t0, saved: true)
        state.profiles[0].favorites = [fav]
        let pin = tab("pin", at: t0, saved: true), inFolder = tab("folder", at: t0, saved: true)
        let x = tab("x", at: t0), y = tab("y", at: t0)
        state.spaces[0].pinned = [.tab(pin), .folder(Folder(id: UUID(), name: "f", isOpen: true, children: [.tab(inFolder)]))]
        state.spaces[0].tabs = [x, y]
        state.spaces[0].selectedTabID = pin.id
        state.spaces[0].split = Split(leftTabID: pin.id, rightTabID: x.id, ratio: 0.5, activeSide: .left)
        let o1 = tab("o1", at: t0), o2 = tab("o2", at: t0)
        let other = space("B", profileID: profileID, tabs: [o1, o2], selected: o2.id,
                          split: Split(leftTabID: o1.id, rightTabID: o2.id, ratio: 0.5, activeSide: .right))
        state.spaces.append(other)
        let (b, box) = browser(state)
        b.selectTab(x.id)
        b.selectTab(pin.id)
        let deleted = b.activeSpace.id

        b.deleteSpace(deleted)
        #expect(b.state.spaces.map(\.id) == [other.id])
        #expect(b.activeSpace.id == other.id)
        #expect(b.selectedTabID == o2.id)
        #expect(b.displayedSplit?.leftTabID == o1.id)
        let discarded = box.events.compactMap { event -> Set<UUID>? in
            if case .discard(let ids, true) = event { return Set(ids) } else { return nil }
        }
        #expect(discarded.contains([pin.id, inFolder.id, x.id, y.id]))
        #expect(b.state.tab(pin.id) == nil && b.state.tab(x.id) == nil)
        // お気に入りはプロファイルのものなので残る
        #expect(b.state.tab(fav.id) != nil)
        #expect(!b.visited.contains(pin.id) && !b.visited.contains(x.id))
        #expect(isConsistent(b))
        // 消したタブを指す操作をしても何も起きない
        b.selectTab(x.id)
        b.closeTab(pin.id)
        #expect(b.selectedTabID == o2.id)
        #expect(isConsistent(b))
    }

    @Test func 消したSpaceのタブを戻すと今のSpaceに入る() throws {
        let (b, _) = browser(.initial())
        let work = b.createSpace(name: "仕事", color: "#a493e0", profileID: b.state.profiles[0].id)
        let a = b.openTab(url: URL(string: "https://a.example/")!, origin: .user, select: true)
        b.closeTab(a)
        b.switchSpace(offset: -1)
        let home = b.activeSpace.id
        b.deleteSpace(work)
        let restored = try #require(b.reopenClosedTab())
        #expect(b.activeSpace.id == home)
        #expect(b.selectedTabID == restored)
        #expect(isConsistent(b))
    }

    // MARK: 閉じる

    @Test func 分割の選んでいない側を閉じると分割を解き_選択はそのまま() {
        var state = BrowserState.initial()
        let l = tab("l", at: t0), r = tab("r", at: t0)
        state.spaces[0].tabs = [l, r]
        let (b, _) = browser(state)
        #expect(b.makeSplit(left: l.id, right: r.id))
        b.closeTab(l.id)
        #expect(b.activeSpace.split == nil)
        #expect(b.selectedTabID == r.id)
        #expect(isConsistent(b))
    }

    /// 裏の Space のページが `window.close()` した、ダウンロードだけのタブを閉じた、など
    @Test func 裏のSpaceで分割の片方が閉じたら_戻ったときに残った側を出す() {
        var state = BrowserState.initial()
        let profileID = state.profiles[0].id
        let here = tab("here", at: t0)
        state.spaces[0].tabs = [here]
        state.spaces[0].selectedTabID = here.id
        let l = tab("l", at: t0), r = tab("r", at: t0)
        let back = space("B", profileID: profileID, tabs: [l, r], selected: r.id,
                         split: Split(leftTabID: l.id, rightTabID: r.id, ratio: 0.5, activeSide: .right))
        state.spaces.append(back)
        let (b, _) = browser(state)
        b.pageRequestedClose(r.id)
        #expect(b.selectedTabID == here.id)
        #expect(b.state.space(back.id)?.split == nil)
        #expect(b.state.space(back.id)?.selectedTabID == l.id)
        #expect(isConsistent(b))
        b.switchSpace(back.id)
        #expect(b.selectedTabID == l.id)
    }

    @Test func Spaceの最後のタブを閉じると何も選ばない() {
        let (b, _) = browser(.initial())
        let only = b.openTab(url: URL(string: "https://only.example/")!, origin: .user, select: true)
        b.closeTab(only)
        #expect(b.selectedTabID == nil)
        #expect(b.activeSpace.tabs.isEmpty)
        #expect(b.state.archive.count == 1)
        #expect(isConsistent(b))
        // 何もないところで閉じる・前後へ動いても変わらない
        b.closeSelectedTab()
        b.selectAdjacentTab(offset: 1)
        #expect(b.selectedTabID == nil)
        #expect(b.state.archive.count == 1)
    }

    /// ダウンロードの URL を開いただけのタブ（TabRuntime が `remember: false` で閉じる）は、アーカイブにも ⌘⇧T にも残さない
    @Test func 覚えずに閉じたタブはアーカイブに残さない() {
        let (b, box) = browser(.initial())
        let page = b.openTab(url: URL(string: "https://page.example/")!, origin: .user, select: true)
        let dl = b.openTab(url: URL(string: "https://files.example/a.zip")!, origin: .page(opener: page), select: true)
        b.closeTab(dl, remember: false)
        #expect(b.state.archive.isEmpty)
        #expect(!b.canReopenClosedTab)
        #expect(b.selectedTabID == page)
        #expect(box.events.contains(.discard([dl], removeSavedState: true)))
        #expect(isConsistent(b))
    }
}
