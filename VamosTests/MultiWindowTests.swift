import Foundation
import Testing
@testable import Vamos

/// 複数のウィンドウ（9.16）。サイドバーの中身は共通、選択・表示中の Space・分割・サイドバーはウィンドウごと。
/// 同じタブを 2 つのウィンドウで選んだときのふるまいは、Arc で確かめたもの【実測 2026-12-03】
@MainActor
struct MultiWindowTests {
    private let blank = URL(string: "https://example.com/")!

    /// 窓 A でタブを 2 つ開いた Browser
    private func twoTabs() -> (Browser, a: UUID, x: UUID, y: UUID) {
        let browser = Browser(state: .initial())
        // 保存すると秒より細かい時刻は落ちるので、秒ちょうどの時計にする
        browser.now = { Date(timeIntervalSince1970: 1_800_000_000) }
        let a = browser.focusedWindowID!
        let x = browser.openTab(url: blank, origin: .user, select: true)
        let y = browser.openTab(url: URL(string: "https://example.org/")!, origin: .user, select: true)
        return (browser, a, x, y)
    }

    @Test func 初めの状態にはウィンドウが1つある() {
        let state = BrowserState.initial()
        #expect(state.windows.count == 1)
        #expect(state.focusedWindowID == state.windows[0].id)
    }

    @Test func 新しいウィンドウは前のウィンドウと同じSpaceで_何も選ばない() {
        let (browser, a, _, y) = twoTabs()
        let space2 = browser.createSpace(name: "仕事", color: SpaceColor.swatches[1], profileID: browser.state.profiles[0].id)
        let b = browser.openWindow()
        #expect(browser.focusedWindowID == b)
        #expect(browser.activeSpace.id == space2)
        #expect(browser.selectedTabID == nil)
        // 元のウィンドウの選択はそのまま
        browser.focusWindow(a)
        browser.switchSpace(browser.state.spaces[0].id)
        #expect(browser.selectedTabID == y)
        #expect(browser.window(b)?.activeSpaceID == space2)
    }

    @Test func サイドバーは共通で_選択はウィンドウごと() {
        let (browser, a, x, y) = twoTabs()
        let b = browser.openWindow()
        browser.selectTab(x)
        // B で開いたタブは A のサイドバーにも出る
        let z = browser.openTab(url: blank, origin: .user, select: true)
        let fromA = WindowBrowser(model: browser, windowID: a)
        let fromB = WindowBrowser(model: browser, windowID: b)
        #expect(fromA.activeSpace.tabs.map(\.id) == fromB.activeSpace.tabs.map(\.id))
        #expect(fromA.activeSpace.tabs.contains { $0.id == z })
        #expect(fromA.selectedTabID == y)
        #expect(fromB.selectedTabID == z)
        // A の部品からの操作は A で行う
        fromA.selectTab(x)
        #expect(fromA.selectedTabID == x)
        #expect(fromB.selectedTabID == z)
    }

    @Test func 同じタブは最後に選んだウィンドウが本物を持つ() {
        let (browser, a, x, _) = twoTabs()
        browser.selectTab(x)
        let b = browser.openWindow()
        browser.selectTab(x)
        // B が最後に選んだ：B が本物、A は写し
        #expect(browser.shows(x, in: b))
        #expect(!browser.shows(x, in: a))
        // A で写しを押すと、A へ移る
        browser.claim(x, in: a)
        #expect(browser.shows(x, in: a))
        #expect(!browser.shows(x, in: b))
        // A でもう一度選び直しても A のまま。B で選び直すと B へ
        browser.focusWindow(b)
        browser.selectTab(x)
        #expect(browser.shows(x, in: b) && !browser.shows(x, in: a))
    }

    @Test func 本物を持つウィンドウがほかのタブへ移ると_残ったウィンドウが自動で持つ() {
        let (browser, a, x, y) = twoTabs()
        browser.selectTab(x)
        let b = browser.openWindow()
        browser.selectTab(x)
        #expect(!browser.shows(x, in: a))
        browser.selectTab(y)  // B が y へ
        #expect(browser.shows(x, in: a))
        #expect(browser.shows(y, in: b))
    }

    @Test func ほかのウィンドウで閉じたタブを選んでいたウィンドウは空になる() {
        let (browser, a, x, y) = twoTabs()
        browser.selectTab(x)
        browser.openWindow()
        browser.selectTab(x)
        // B で x を閉じる：B は隣（y）へ、A は隣へ移らず何も選ばない
        browser.closeTab(x)
        #expect(browser.selectedTabID == y)
        #expect(browser.window(a)?.selectedTabID(in: browser.state.spaces[0].id) == nil)
        #expect(WindowBrowser(model: browser, windowID: a).selectedTabID == nil)
        // A を前に出しても空のまま
        browser.focusWindow(a)
        #expect(browser.selectedTabID == nil)
    }

    @Test func ほかのウィンドウで分割の片方を閉じたら_分割を解く() {
        let (browser, a, x, y) = twoTabs()
        browser.makeSplit(left: x, right: y)
        let b = browser.openWindow()
        browser.closeTab(x)
        #expect(browser.window(a)?.split(in: browser.state.spaces[0].id) == nil)
        #expect(browser.window(b) != nil)
        #expect(browser.state == browser.state.repaired())
    }

    @Test func ウィンドウを閉じてもタブは閉じない() {
        let (browser, _, x, y) = twoTabs()
        let b = browser.openWindow()
        browser.closeWindow(b)
        #expect(browser.state.tab(x) != nil && browser.state.tab(y) != nil)
        #expect(browser.state.windows.count == 1)
    }

    @Test func 最後のウィンドウを閉じて開き直すと_最後の見え方に戻る() {
        let (browser, a, _, y) = twoTabs()
        browser.closeWindow(a)
        #expect(browser.state.windows.isEmpty)
        #expect(browser.focusedWindowID == nil)
        let reopened = browser.openWindow()
        #expect(browser.focusedWindowID == reopened)
        #expect(browser.selectedTabID == y)
    }

    @Test func 自動アーカイブとアンロードはどのウィンドウで表示中のタブも外さない() {
        let (browser, a, x, y) = twoTabs()
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        browser.now = { clock }
        browser.selectTab(x)
        let b = browser.openWindow()
        browser.selectTab(y)
        browser.focusWindow(a)
        #expect(browser.displayedTabIDs == [x, y])
        #expect(browser.isDisplayed(x) && browser.isDisplayed(y))
        clock += 48 * 3600
        #expect(browser.archiveStaleTabs().isEmpty)
        _ = b
    }

    @Test func ページが開いたタブは開いた元のウィンドウに開く() {
        let (browser, a, x, _) = twoTabs()
        browser.selectTab(x)
        let b = browser.openWindow()
        // 今のウィンドウは B。A で表示中の x が開いたタブは A に開き、A で選ぶ
        let child = browser.openTab(url: blank, origin: .page(opener: x), select: true)
        #expect(browser.focusedWindowID == b)
        #expect(browser.selectedTabID == nil)
        #expect(browser.window(a)?.selectedTabID(in: browser.state.spaces[0].id) == child)
        // 並びは開いた元の直下
        let tabs = browser.state.spaces[0].tabs.map(\.id)
        #expect(tabs.firstIndex(of: child) == tabs.firstIndex(of: x)! + 1)
    }

    @Test func ウィンドウを保存して読み直すと_それぞれの見え方と位置が戻る() throws {
        let (browser, a, x, y) = twoTabs()
        browser.selectTab(x)
        browser.setSidebarPinned(false)
        let b = browser.openWindow()
        browser.setSidebarWidth(320)
        browser.selectTab(y)
        browser.setWindowFrame(a, "{{10, 20}, {900, 700}}")
        browser.setWindowFrame(b, "{{40, 50}, {1000, 800}}")
        let data = try StateCoding.encoder().encode(browser.state)
        let loaded = Browser(state: try StateMigration.decode(data) { _ in })
        #expect(loaded.state == browser.state)
        #expect(loaded.focusedWindowID == b)
        #expect(loaded.window(a)?.selectedTabID(in: loaded.state.spaces[0].id) == x)
        #expect(loaded.window(a)?.sidebarPinned == false)
        #expect(loaded.window(b)?.sidebarWidth == 320)
        #expect(loaded.window(a)?.frame == "{{10, 20}, {900, 700}}")
        loaded.focusWindow(a)
        #expect(loaded.selectedTabID == x)
        #expect(loaded.state.settings.sidebarPinned == false)
    }

    @Test func 前の版の状態ファイルは1つのウィンドウとして読む() throws {
        let (browser, _, x, y) = twoTabs()
        browser.makeSplit(left: x, right: y)
        browser.setSidebarWidth(300)
        // 版 1 の形：windows と focusedWindowID がない
        var json = try JSONSerialization.jsonObject(with: StateCoding.encoder().encode(browser.state)) as! [String: Any]
        json["formatVersion"] = 1
        json["windows"] = nil
        json["focusedWindowID"] = nil
        var kept: Int?
        let state = try StateMigration.decode(JSONSerialization.data(withJSONObject: json)) { kept = $0 }
        #expect(kept == 1)
        #expect(state.formatVersion == 2)
        let loaded = Browser(state: state)
        #expect(loaded.state.windows.count == 1)
        #expect(loaded.focusedWindowID == loaded.state.windows[0].id)
        #expect(loaded.selectedTabID == y)
        #expect(loaded.displayedSplit?.leftTabID == x)
        #expect(loaded.state.windows[0].sidebarWidth == 300)
    }

    @Test func 壊れた前の版の状態ファイルからも拾える() throws {
        let (browser, _, _, _) = twoTabs()
        var json = try JSONSerialization.jsonObject(with: StateCoding.encoder().encode(browser.state)) as! [String: Any]
        json["formatVersion"] = 1
        json["windows"] = nil
        json["focusedWindowID"] = nil
        json["archive"] = "壊れた"
        let salvaged = try #require(StateSalvage.salvage(JSONSerialization.data(withJSONObject: json)))
        #expect(salvaged.state.spaces[0].tabs.count == 2)
        #expect(Browser(state: salvaged.state).state.windows.count == 1)
    }

    @Test func 壊れたウィンドウの見え方は直して読む() throws {
        let (browser, _, x, _) = twoTabs()
        let b = browser.openWindow()
        var state = browser.state
        let w = state.windows.firstIndex { $0.id != b }!
        state.windows[w].activeSpaceID = UUID()
        state.windows[w].spaces = [.init(spaceID: UUID(), selectedTabID: x, split: nil), .init(spaceID: state.spaces[0].id, selectedTabID: UUID(), split: nil)]
        state.windows[w].sidebarWidth = .nan
        state.windows.append(state.windows[w]) // 同じ ID
        let repaired = state.repaired()
        #expect(repaired.windows.count == 2)
        let fixed = repaired.windows.first { $0.id == state.windows[w].id }!
        #expect(fixed.activeSpaceID == repaired.spaces[0].id)
        #expect(fixed.spaces.isEmpty)
        #expect(fixed.sidebarWidth == Settings.default.sidebarWidth)
        #expect(repaired == repaired.repaired())
    }

    @Test func 窓ごとのサイドバーの固定とURLバー() {
        let (browser, a, _, _) = twoTabs()
        let b = browser.openWindow()
        browser.setSidebarPinned(false)
        browser.setURLBarMode(.toolbar)
        #expect(WindowBrowser(model: browser, windowID: a).state.settings.sidebarPinned == true)
        #expect(WindowBrowser(model: browser, windowID: a).state.settings.urlBar == .hover)
        #expect(WindowBrowser(model: browser, windowID: b).state.settings.sidebarPinned == false)
        browser.focusWindow(a)
        #expect(browser.state.settings.urlBar == .hover)
    }
}
