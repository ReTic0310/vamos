import Foundation
import Testing
@testable import Vamos

@MainActor
struct BrowserTests {
    let url = URL(string: "https://example.com/")!

    private func makeBrowser() -> (Browser, Box) {
        let browser = Browser(state: .initial())
        let box = Box()
        browser.onEvent = { box.events.append($0) }
        var t = Date(timeIntervalSince1970: 1_800_000_000)
        browser.now = { t += 1; return t }
        return (browser, box)
    }

    final class Box { var events: [Browser.Event] = [] }

    private func tabs(_ browser: Browser) -> [UUID] { browser.activeSpace.tabs.map(\.id) }

    @Test func コマンドバーから開いたタブはタブの先頭に入り選ばれる() {
        let (browser, _) = makeBrowser()
        let a = browser.openTab(url: url, origin: .user, select: true)
        let b = browser.openTab(url: url, origin: .user, select: true)
        #expect(tabs(browser) == [b, a])
        #expect(browser.selectedTabID == b)
    }

    @Test func ページが開いたタブは元のタブの直下に入る() {
        let (browser, _) = makeBrowser()
        let a = browser.openTab(url: url, origin: .user, select: true)
        let b = browser.openTab(url: url, origin: .user, select: true)
        let c = browser.openTab(url: url, origin: .page(opener: a), select: true)
        #expect(tabs(browser) == [b, a, c])
    }

    @Test func ピン留めから開いたタブはタブの先頭に入る() {
        let (browser, _) = makeBrowser()
        let a = browser.openTab(url: url, origin: .user, select: true)
        let pinned = Tab(id: UUID(), url: url, title: "P", customTitle: nil, savedURL: url, lastActiveAt: .now)
        var state = browser.state
        state.spaces[0].pinned = [.tab(pinned)]
        let browser2 = Browser(state: state)
        let c = browser2.openTab(url: url, origin: .page(opener: pinned.id), select: true)
        #expect(browser2.activeSpace.tabs.map(\.id) == [c, a])
    }

    @Test func 裏で開いたタブは選ばずに先読みを頼む() {
        let (browser, box) = makeBrowser()
        let a = browser.openTab(url: url, origin: .user, select: true)
        let b = browser.openTab(url: url, origin: .page(opener: a), select: false)
        #expect(browser.selectedTabID == a)
        #expect(box.events.contains(.preload(b)))
    }

    @Test func タブを閉じるとアーカイブに入り_直前に見ていたタブを選ぶ() {
        let (browser, box) = makeBrowser()
        let a = browser.openTab(url: url, origin: .user, select: true)
        let b = browser.openTab(url: url, origin: .user, select: true)
        let c = browser.openTab(url: url, origin: .user, select: true)
        browser.selectTab(a)
        browser.selectTab(c)
        browser.closeSelectedTab()
        #expect(tabs(browser) == [b, a])
        #expect(browser.selectedTabID == a)
        #expect(browser.state.archive.first?.closedByUser == true)
        #expect(box.events.contains(.discard([c], removeSavedState: true)))
    }

    @Test func 見ていたタブがなければ隣のタブを選び_それもなければ空() {
        var state = BrowserState.initial()
        let t = (0..<3).map { _ in Tab(id: UUID(), url: url, title: "", customTitle: nil, savedURL: nil, lastActiveAt: .now) }
        state.spaces[0].tabs = t
        state.spaces[0].selectedTabID = t[1].id
        let browser = Browser(state: state)
        browser.closeSelectedTab()
        #expect(browser.selectedTabID == t[2].id)
        browser.closeSelectedTab()
        #expect(browser.selectedTabID == t[0].id)
        browser.closeSelectedTab()
        #expect(browser.selectedTabID == nil)
        browser.closeSelectedTab() // 選んでいるタブがなければ何もしない
        #expect(browser.state.archive.count == 3)
    }

    @Test func ピン留めを閉じるとアンロードしてsavedURLに戻し_項目は残る() {
        let saved = URL(string: "https://example.com/home")!
        var state = BrowserState.initial()
        let pinned = Tab(id: UUID(), url: URL(string: "https://example.com/elsewhere")!, title: "P", customTitle: nil, savedURL: saved, lastActiveAt: .now)
        state.spaces[0].pinned = [.tab(pinned)]
        state.spaces[0].selectedTabID = pinned.id
        let browser = Browser(state: state)
        browser.closeSelectedTab()
        #expect(browser.state.tab(pinned.id)?.url == saved)
        #expect(browser.state.archive.isEmpty)
        #expect(browser.selectedTabID == nil)
    }

    @Test func window_closeで開いた元のタブへ戻る() {
        let (browser, _) = makeBrowser()
        let a = browser.openTab(url: url, origin: .user, select: true)
        let b = browser.openTab(url: url, origin: .user, select: true)
        let popup = browser.openTab(url: url, origin: .page(opener: a), select: true)
        #expect(browser.selectedTabID == popup)
        browser.pageRequestedClose(popup)
        #expect(browser.selectedTabID == a)
        _ = b
    }

    @Test func 次のタブと番号でのタブはサイドバーの並びで数える() {
        var state = BrowserState.initial()
        let mk = { Tab(id: UUID(), url: self.url, title: "", customTitle: nil, savedURL: self.url, lastActiveAt: .now) }
        let fav = mk(), p1 = mk(), hidden = mk(), tab = mk()
        state.profiles[0].favorites = [fav]
        state.spaces[0].pinned = [.tab(p1), .folder(Folder(id: UUID(), name: "f", isOpen: false, children: [.tab(hidden)]))]
        state.spaces[0].tabs = [tab]
        let browser = Browser(state: state)
        #expect(browser.state.sidebarOrder(spaceID: browser.activeSpace.id) == [fav.id, p1.id, tab.id])
        browser.selectTab(atIndex: 3)
        #expect(browser.selectedTabID == tab.id)
        browser.selectAdjacentTab(offset: 1)
        #expect(browser.selectedTabID == fav.id)
        browser.selectAdjacentTab(offset: -1)
        #expect(browser.selectedTabID == tab.id)
    }

    @Test func ページの移動はタブのURLと題名に追従する() {
        let (browser, box) = makeBrowser()
        let a = browser.openTab(url: url, origin: .user, select: true)
        browser.pageCommitted(a, url: URL(string: "https://example.org/")!)
        browser.pageTitleChanged(a, title: "Org")
        #expect(browser.selectedTab?.url.host() == "example.org")
        #expect(browser.selectedTab?.title == "Org")
        #expect(box.events.last == .changed)
    }

    @Test func 閉じたタブは新しい順に元のSpaceのタブの先頭へ戻る() {
        let (browser, _) = makeBrowser()
        let home = browser.activeSpace.id
        let a = browser.openTab(url: URL(string: "https://a.example/")!, origin: .user, select: true)
        browser.closeTab(a)
        let work = browser.createSpace(name: "仕事", color: "#E8C25E", profileID: browser.state.profiles[0].id)
        let b = browser.openTab(url: URL(string: "https://b.example/")!, origin: .user, select: true)
        browser.closeTab(b)
        #expect(browser.canReopenClosedTab)
        browser.reopenClosedTab()
        #expect(browser.activeSpace.id == work)
        #expect(browser.selectedTab?.url.host() == "b.example")
        browser.reopenClosedTab()
        #expect(browser.activeSpace.id == home)
        #expect(browser.activeSpace.tabs.first?.url.host() == "a.example")
        #expect(browser.selectedTab?.url.host() == "a.example")
        #expect(!browser.canReopenClosedTab)
    }

    @Test func 使っていないタブは時間を過ぎるとアーカイブへ移る() {
        let browser = Browser(state: .initial())
        var t = Date(timeIntervalSince1970: 1_800_000_000)
        browser.now = { t }
        let old = browser.openTab(url: URL(string: "https://old.example/")!, origin: .user, select: false)
        let busy = browser.openTab(url: URL(string: "https://busy.example/")!, origin: .user, select: false)
        let shown = browser.openTab(url: url, origin: .user, select: true)
        t += 13 * 3600
        let fresh = browser.openTab(url: URL(string: "https://fresh.example/")!, origin: .user, select: false)
        let moved = browser.archiveStaleTabs(busy: [busy])
        #expect(moved == [old])
        #expect(Set(browser.activeSpace.tabs.map(\.id)) == [busy, shown, fresh])
        #expect(browser.state.archive.first?.url.host() == "old.example")
        #expect(browser.state.archive.first?.closedByUser == false)
        // 自動で移したものは ⌘⇧T の対象にしない
        #expect(!browser.canReopenClosedTab)
        browser.updateSettings { $0.archiveAfterHours = nil }
        t += 100 * 3600
        #expect(browser.archiveStaleTabs().isEmpty)
    }

    @Test func アーカイブは30日で消える() {
        let browser = Browser(state: .initial())
        var t = Date(timeIntervalSince1970: 1_800_000_000)
        browser.now = { t }
        let a = browser.openTab(url: URL(string: "https://a.example/")!, origin: .user, select: true)
        browser.closeTab(a)
        t += 31 * 24 * 3600
        let b = browser.openTab(url: URL(string: "https://b.example/")!, origin: .user, select: true)
        browser.closeTab(b)
        #expect(browser.state.archive.map { $0.url.host() } == ["b.example"])
    }
}
