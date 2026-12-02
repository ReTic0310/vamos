import Foundation
import Testing
@testable import Vamos

@MainActor
struct OrganizeTests {
    let url = URL(string: "https://example.com/")!

    private func tab(_ title: String = "", saved: Bool = false) -> Tab {
        Tab(id: UUID(), url: url, title: title, customTitle: nil, savedURL: saved ? url : nil, lastActiveAt: .now)
    }

    final class Box { var events: [Browser.Event] = [] }

    private func browser(_ state: BrowserState) -> (Browser, Box) {
        let b = Browser(state: state)
        let box = Box()
        b.onEvent = { box.events.append($0) }
        return (b, box)
    }

    // MARK: Space

    @Test func Spaceを作ると今のSpaceの次に入り切り替わる() {
        let (b, _) = browser(.initial())
        let first = b.activeSpace.id
        let id = b.createSpace(name: "仕事", color: "#C26B6B", profileID: b.state.profiles[0].id)
        #expect(b.state.spaces.map(\.id) == [first, id])
        #expect(b.activeSpace.id == id)
    }

    @Test func Spaceごとに最後に選んだタブを覚える() {
        var state = BrowserState.initial()
        let t = tab()
        state.spaces[0].tabs = [t]
        let (b, _) = browser(state)
        b.selectTab(t.id)
        let other = b.createSpace(name: "B", color: "#000000", profileID: b.state.profiles[0].id)
        #expect(b.selectedTabID == nil)
        b.switchSpace(offset: -1)
        #expect(b.selectedTabID == t.id)
        b.switchSpace(atIndex: 2)
        #expect(b.activeSpace.id == other)
        b.switchSpace(offset: 1) // 端では止まる
        #expect(b.activeSpace.id == other)
    }

    @Test func Spaceを消すとタブも消え_最後の1つは消せない() {
        var state = BrowserState.initial()
        let t = tab()
        state.spaces[0].tabs = [t]
        let (b, box) = browser(state)
        let first = b.activeSpace.id
        b.deleteSpace(first)
        #expect(b.state.spaces.count == 1) // 最後の 1 つ
        let second = b.createSpace(name: "B", color: "#000000", profileID: b.state.profiles[0].id)
        b.switchSpace(first)
        b.deleteSpace(first)
        #expect(b.state.spaces.map(\.id) == [second])
        #expect(b.activeSpace.id == second)
        #expect(box.events.contains(.discard([t.id], removeSavedState: true)))
    }

    // MARK: プロファイル

    @Test func 使っているSpaceがあるプロファイルは消せない() {
        let (b, box) = browser(.initial())
        let main = b.state.profiles[0].id
        #expect(!b.canDeleteProfile(main))
        let work = b.createProfile(name: "仕事")
        #expect(b.canDeleteProfile(work))
        let space = b.createSpace(name: "W", color: "#000000", profileID: work)
        #expect(!b.canDeleteProfile(work))
        b.updateSpace(space, profileID: main)
        let store = b.state.profile(work)!.dataStoreID
        b.deleteProfile(work)
        #expect(b.state.profiles.count == 1)
        #expect(b.state.pendingStoreRemovals == [store])
        #expect(box.events.contains(.removeDataStore(store)))
        b.dataStoreRemoved(store)
        #expect(b.state.pendingStoreRemovals.isEmpty)
    }

    @Test func Spaceのプロファイルを変えるとタブを読み込み直す() {
        var state = BrowserState.initial()
        let t = tab()
        state.spaces[0].tabs = [t]
        let (b, box) = browser(state)
        let work = b.createProfile(name: "仕事")
        b.updateSpace(b.activeSpace.id, profileID: work)
        #expect(b.activeSpace.profileID == work)
        #expect(box.events.contains(.discard([t.id], removeSavedState: false)))
    }

    // MARK: 項目

    @Test func ピン留めの切り替え() {
        var state = BrowserState.initial()
        let a = tab("a"), p = tab("p", saved: true)
        state.spaces[0].tabs = [a]
        state.spaces[0].pinned = [.tab(p)]
        let (b, _) = browser(state)
        b.togglePin(a.id)
        #expect(b.activeSpace.pinned.map(\.id) == [p.id, a.id])
        #expect(b.state.tab(a.id)?.savedURL == url)
        b.togglePin(p.id)
        #expect(b.activeSpace.tabs.map(\.id) == [p.id])
        #expect(b.state.tab(p.id)?.savedURL == nil)
    }

    @Test func 同じ並びの中で後ろへ動かすと落とした位置に入る() {
        var state = BrowserState.initial()
        let t = (0..<4).map { tab("\($0)") }
        state.spaces[0].tabs = t
        let (b, _) = browser(state)
        b.move(t[0].id, to: .tabs(index: 3)) // 2 と 3 のあいだ
        #expect(b.activeSpace.tabs.map(\.title) == ["1", "2", "0", "3"])
        b.move(t[3].id, to: .tabs(index: 0))
        #expect(b.activeSpace.tabs.map(\.title) == ["3", "1", "2", "0"])
    }

    @Test func フォルダへの出し入れと削除() {
        var state = BrowserState.initial()
        let p = tab("p", saved: true), q = tab("q", saved: true)
        state.spaces[0].pinned = [.tab(p), .tab(q)]
        let (b, _) = browser(state)
        let folder = b.createFolder(name: "f")
        b.move(p.id, to: .pinned(parent: folder, index: 0))
        #expect(b.activeSpace.pinned.folder(folder)?.children.map(\.id) == [p.id])
        b.move(folder, to: .pinned(parent: folder, index: 0)) // 自分の中へは入れない
        #expect(b.activeSpace.pinned.map(\.id) == [q.id, folder])
        b.deleteFolder(folder)
        #expect(b.activeSpace.pinned.map(\.id) == [q.id, p.id])
    }

    @Test func タブをお気に入りにするとsavedURLが付き_同じプロファイルのSpaceすべてに出る() {
        var state = BrowserState.initial()
        let a = tab("a")
        state.spaces[0].tabs = [a]
        let (b, _) = browser(state)
        b.move(a.id, to: .favorites(index: 0))
        #expect(b.state.profiles[0].favorites.map(\.id) == [a.id])
        #expect(b.state.tab(a.id)?.savedURL == url)
        b.createSpace(name: "B", color: "#000000", profileID: b.state.profiles[0].id)
        #expect(b.state.sidebarOrder(spaceID: b.activeSpace.id) == [a.id])
    }

    @Test func 別のSpaceへ移すと選択と分割から外れ_プロファイルが違えば読み込み直す() {
        var state = BrowserState.initial()
        let a = tab("a"), c = tab("c")
        state.spaces[0].tabs = [a, c]
        let (b, box) = browser(state)
        let first = b.activeSpace.id
        let work = b.createProfile(name: "仕事")
        let other = b.createSpace(name: "W", color: "#000000", profileID: work)
        b.switchSpace(first)
        b.selectTab(c.id)
        b.selectTab(a.id)
        b.move(a.id, to: .space(other))
        #expect(b.activeSpace.tabs.map(\.id) == [c.id])
        #expect(b.selectedTabID == c.id)
        #expect(b.state.space(other)?.tabs.map(\.id) == [a.id])
        #expect(box.events.contains(.discard([a.id], removeSavedState: false)))
    }

    @Test func 登録し直しと名前の変更と削除() {
        var state = BrowserState.initial()
        var p = tab("p", saved: true)
        p.url = URL(string: "https://example.com/elsewhere")!
        state.spaces[0].pinned = [.tab(p)]
        let (b, box) = browser(state)
        b.saveCurrentURL(p.id)
        #expect(b.state.tab(p.id)?.savedURL == p.url)
        b.rename(p.id, to: "名前")
        #expect(b.state.tab(p.id)?.customTitle == "名前")
        b.rename(p.id, to: " ")
        #expect(b.state.tab(p.id)?.customTitle == nil)
        b.deleteItem(p.id)
        #expect(b.activeSpace.pinned.isEmpty)
        #expect(b.state.archive.isEmpty)
        #expect(box.events.contains(.discard([p.id], removeSavedState: true)))
    }
}
