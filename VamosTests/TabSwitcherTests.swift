import AppKit
import Testing
@testable import Vamos

/// ⌃Tab の切り替え（9.18）。Arc で測った動き【実測 2026-12-03】に合うか
@MainActor
struct TabSwitcherTests {
    let url = URL(string: "about:blank")!

    private func makeBrowser() -> Browser {
        let browser = Browser(state: .initial())
        var t = Date(timeIntervalSince1970: 1_800_000_000)
        browser.now = { t += 1; return t }
        return browser
    }

    // MARK: - 合成のキー

    static func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags, characters: String = "\t") -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                         characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
    }

    static func flags(_ flags: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                         characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 59)!
    }

    static let ctrlTab = key(48, [.control])
    static let ctrlShiftTab = key(48, [.control, .shift])
    static let ctrlEsc = key(53, [.control], characters: "\u{1b}")
    static let release = flags([])

    /// 時間で動く所を手で進める切り替え。並びは `ids` を使う
    @MainActor final class Harness {
        let controller = TabSwitchController()
        var ids: [UUID]
        var startsWithCurrent = true
        var control = true
        var timers: [@MainActor () -> Void] = []
        var committed: [UUID] = []
        var presented: [TabSwitcherSession] = []
        var dismissed = 0

        init(_ ids: [UUID]) {
            self.ids = ids
            controller.recent = { [unowned self] in (self.ids, self.startsWithCurrent) }
            controller.commit = { [unowned self] in self.committed.append($0) }
            controller.present = { [unowned self] in self.presented.append($0) }
            controller.dismiss = { [unowned self] in self.dismissed += 1 }
            controller.controlIsDown = { [unowned self] in self.control }
            controller.schedule = { [unowned self] _, work in
                self.timers.append(work)
                let index = self.timers.count - 1
                return { [weak self] in self?.timers[index] = {} }
            }
        }

        func fireTimers() {
            let pending = timers
            timers = []
            pending.forEach { $0() }
        }

        @discardableResult func send(_ event: NSEvent) -> Bool { controller.handle(event) }
    }

    // MARK: - 並び

    @Test func 並びは今のタブを先頭に最近使った順で_閉じたタブは除く() {
        let browser = makeBrowser()
        let a = browser.openTab(url: url, origin: .user, select: true)
        let b = browser.openTab(url: url, origin: .user, select: true)
        let c = browser.openTab(url: url, origin: .user, select: true)
        #expect(browser.recentTabs() == [c, b, a])
        browser.selectTab(a)
        #expect(browser.recentTabs() == [a, c, b])
        browser.closeTab(c)
        #expect(!browser.recentTabs().contains(c))
        #expect(browser.recentTabs().first == browser.selectedTabID)
        // 最大 5 つ
        for _ in 0..<6 { browser.openTab(url: url, origin: .user, select: true) }
        #expect(browser.recentTabs().count == TabSwitcherSession.limit)
    }

    @Test func 並びはSpaceをまたぎ_移った先のSpaceのタブも使ったに数える() {
        let browser = makeBrowser()
        let home = browser.state.activeSpaceID
        let a = browser.openTab(url: url, origin: .user, select: true)
        let work = browser.createSpace(name: "仕事", color: SpaceColor.swatches[1], profileID: browser.state.profiles[0].id)
        browser.switchSpace(work)
        let x = browser.openTab(url: url, origin: .user, select: true)
        browser.switchSpace(home)
        // 戻った Space で選んでいた a が今。直前は別の Space の x
        #expect(browser.recentTabs().prefix(2) == [a, x])

        // 短く押すと x へ：その Space へ移る
        let harness = Harness(browser.recentTabs())
        harness.controller.commit = { browser.reveal($0) }
        harness.send(Self.ctrlTab)
        harness.send(Self.release)
        #expect(browser.state.activeSpaceID == work)
        #expect(browser.selectedTabID == x)
    }

    // MARK: - 1 回分の並びと選び

    @Test func 選びは2番目から始まり_Tabで右へ端で回り_ShiftTabで左へ() throws {
        let ids = (0..<7).map { _ in UUID() }
        var session = try #require(TabSwitcherSession(recent: ids, startsWithCurrent: true))
        #expect(session.items == Array(ids.prefix(5)))
        #expect(session.selection == 1)
        for _ in 0..<6 { session.move(1) }       // Arc で 6 回足して回ったのと同じ
        #expect(session.selection == 2)
        session.move(-1)
        #expect(session.selection == 1)
        session.move(-2)
        #expect(session.selection == 4)
        let reversed = try #require(TabSwitcherSession(recent: ids, startsWithCurrent: true, reverse: true))
        #expect(reversed.selection == 4)
        // 今のタブまで回ったら、離しても移らない
        var back = try #require(TabSwitcherSession(recent: ids, startsWithCurrent: true))
        back.move(-1)
        #expect(back.target == nil)
        // 今のタブだけなら出さない。選んでいるタブがない空の状態では先頭から
        #expect(TabSwitcherSession(recent: [ids[0]], startsWithCurrent: true) == nil)
        let empty = try #require(TabSwitcherSession(recent: [ids[0]], startsWithCurrent: false))
        #expect(empty.target == ids[0])
    }

    // MARK: - キー

    @Test func 短く押すと一覧を出さずに直前のタブへ移る() {
        let ids = (0..<4).map { _ in UUID() }
        let h = Harness(ids)
        #expect(h.send(Self.ctrlTab))
        #expect(h.send(Self.release) == false)   // ⌃ の上げ下げはほかへも渡す
        #expect(h.committed == [ids[1]])
        #expect(h.presented.isEmpty)
        // 遅れて時計が来ても何もしない
        h.fireTimers()
        #expect(h.presented.isEmpty && h.committed.count == 1)
        #expect(!h.controller.isActive)
    }

    @Test func 押し続けると少しして一覧を出し_離すと選んだタブへ移る() {
        let ids = (0..<4).map { _ in UUID() }
        let h = Harness(ids)
        h.send(Self.ctrlTab)
        #expect(h.presented.isEmpty)
        h.fireTimers()
        #expect(h.presented.last?.selection == 1)
        h.send(Self.ctrlTab)
        #expect(h.presented.last?.selection == 2)
        h.send(Self.release)
        #expect(h.committed == [ids[2]])
        #expect(h.dismissed == 1)
    }

    @Test func 二回目のTabですぐ出し_5つの中で回る() {
        let ids = (0..<8).map { _ in UUID() }
        let h = Harness(ids)
        h.send(Self.ctrlTab)
        h.send(Self.ctrlTab)                          // 待たずに出る
        #expect(h.presented.count == 1)
        #expect(h.presented.last?.items.count == 5)
        for _ in 0..<6 { h.send(Self.ctrlTab) }
        h.send(Self.ctrlShiftTab)
        // 1 → 2 → +6 で 3 → −1 で 2
        #expect(h.presented.last?.selection == 2)
        h.send(Self.release)
        #expect(h.committed == [ids[2]])
    }

    @Test func ShiftTabで始めると末尾から選ぶ() {
        let ids = (0..<3).map { _ in UUID() }
        let h = Harness(ids)
        h.send(Self.ctrlShiftTab)
        h.send(Self.release)
        #expect(h.committed == [ids[2]])
    }

    @Test func Escで移らずに閉じる() {
        let ids = (0..<3).map { _ in UUID() }
        let h = Harness(ids)
        h.send(Self.ctrlTab)
        h.send(Self.ctrlTab)
        #expect(h.send(Self.ctrlEsc))
        #expect(h.dismissed == 1)
        h.send(Self.release)
        #expect(h.committed.isEmpty)
        // 出す前の Esc も同じ
        h.send(Self.ctrlTab)
        #expect(h.send(Self.ctrlEsc))
        h.fireTimers()
        #expect(h.presented.count == 1)
        #expect(h.committed.isEmpty)
    }

    @Test func 離したのを取りこぼしたら出さずに移る() {
        let ids = (0..<3).map { _ in UUID() }
        let h = Harness(ids)
        h.send(Self.ctrlTab)
        h.control = false
        h.fireTimers()
        #expect(h.presented.isEmpty)
        #expect(h.committed == [ids[1]])
    }

    @Test func ポインタを重ねると選び_押すと移る() {
        let ids = (0..<4).map { _ in UUID() }
        let h = Harness(ids)
        h.send(Self.ctrlTab)
        h.send(Self.ctrlTab)
        h.controller.hover(3)
        #expect(h.presented.last?.selection == 3)
        h.controller.click(0)
        // 今のタブを押したら移らない
        #expect(h.committed.isEmpty)
        #expect(!h.controller.isActive)
    }

    @Test func ほかのキーと修飾の組み合わせには手を出さない() {
        let h = Harness((0..<3).map { _ in UUID() })
        #expect(h.send(Self.key(48, [])) == false)                    // ページの Tab
        #expect(h.send(Self.key(48, [.shift])) == false)
        #expect(h.send(Self.key(48, [.control, .command])) == false)
        #expect(h.send(Self.key(48, [.control, .option])) == false)
        #expect(h.send(Self.key(53, [], characters: "\u{1b}")) == false)  // 一覧がないときの Esc
        #expect(!h.controller.isActive)
        // 候補がなければ受け取るだけ（AppKit のフォーカス移動にもしない）
        let lonely = Harness([UUID()])
        #expect(lonely.send(Self.ctrlTab))
        #expect(!lonely.controller.isActive)
    }

    // MARK: - 縮小画像

    @Test func 縮小画像は上限を超えたら古いものから捨てる() {
        let cache = TabThumbnails(capacity: 3)
        let ids = (0..<5).map { _ in UUID() }
        for id in ids { cache.store(NSImage(size: NSSize(width: 4, height: 4)), for: id) }
        #expect(cache.count == 3)
        #expect(cache.image(for: ids[0]) == nil && cache.image(for: ids[1]) == nil)
        #expect(cache.image(for: ids[4]) != nil)
        // 使い直すと新しい扱い
        cache.store(NSImage(size: NSSize(width: 4, height: 4)), for: ids[2])
        cache.store(NSImage(size: NSSize(width: 4, height: 4)), for: ids[0])
        #expect(cache.image(for: ids[2]) != nil && cache.image(for: ids[3]) == nil)
        cache.remove([ids[2]])
        #expect(cache.count == 2)
    }
}

/// ウィンドウを組み立てて、⌃Tab がウィンドウのキーの経路で動くか（画面には出さない）
@MainActor @Suite(.serialized)
final class TabSwitcherWindowTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "VamosSwitcher-\(UUID().uuidString)")
    let service = TestKeychain.service("Vamos Passwords Test ")
    let session: AppSession
    let manager: WindowManager

    init() {
        session = AppSession(directory: directory, dataStores: .memory, passwordService: service)
        manager = WindowManager(session: session, favicons: FaviconStore(directory: directory.appending(path: "icons")))
        manager.showsWindows = false
        manager.restoreWindows()
    }

    isolated deinit {
        manager.isTerminating = true
        for controller in manager.controllers { controller.window?.close() }
        session.runtime.discard(session.browser.state.spaces.flatMap { $0.tabs.map(\.id) }, removeSavedState: true)
        try? FileManager.default.removeItem(at: directory)
        PasswordStore.removeAllKeychainItems(service: service)
    }

    private let blank = URL(string: "about:blank")!

    @Test func ウィンドウのキーの経路で切り替わり_一覧を出して閉じる() throws {
        let controller = manager.controllers[0]
        let window = try #require(controller.window)
        var timers: [@MainActor () -> Void] = []
        controller.switcher.schedule = { _, work in timers.append(work); return {} }
        controller.switcher.controlIsDown = { true }
        let a = controller.model.openTab(url: blank, origin: .user, select: true)
        let b = controller.model.openTab(url: blank, origin: .user, select: true)
        let c = controller.model.openTab(url: blank, origin: .user, select: true)

        // メニューより先にウィンドウが受け取る
        #expect(window.performKeyEquivalent(with: TabSwitcherTests.ctrlTab))
        window.sendEvent(TabSwitcherTests.release)
        #expect(controller.model.selectedTabID == b)
        #expect(controller.switcherPanelView == nil)

        // 押したまま 2 回：一覧が出て、3 番目（a）を選ぶ
        #expect(window.performKeyEquivalent(with: TabSwitcherTests.ctrlTab))
        #expect(window.performKeyEquivalent(with: TabSwitcherTests.ctrlTab))
        let panel = try #require(controller.switcherPanelView)
        #expect(panel.items.map(\.id) == [b, c, a])
        #expect(panel.selection == 2)
        window.sendEvent(TabSwitcherTests.release)
        #expect(controller.model.selectedTabID == a)
        #expect(controller.switcherPanelView == nil)
        _ = timers
    }

    @Test func プライベートのウィンドウは自分のタブだけを並べる() {
        let normal = manager.controllers[0]
        let n1 = normal.model.openTab(url: blank, origin: .user, select: true)
        let n2 = normal.model.openTab(url: blank, origin: .user, select: true)
        let privateWindow = manager.newPrivateWindow()
        let p1 = privateWindow.model.openTab(url: blank, origin: .user, select: true)
        let p2 = privateWindow.model.openTab(url: blank, origin: .user, select: true)
        #expect(privateWindow.model.recentTabs() == [p2, p1])
        #expect(Set(normal.model.recentTabs()) == [n1, n2])
        #expect(normal.model.recentTabs().allSatisfy { ![p1, p2].contains($0) })
        privateWindow.window?.close()
    }

    @Test func ウィンドウごとに自分の並びを持つ() {
        let a = manager.controllers[0]
        let x = a.model.openTab(url: blank, origin: .user, select: true)
        let y = a.model.openTab(url: blank, origin: .user, select: true)
        let b = manager.newWindow()
        b.model.selectTab(x)
        #expect(b.model.recentTabs() == [x])
        #expect(a.model.recentTabs() == [y, x])
        b.window?.close()
    }
}
