import AppKit
import Testing
import WebKit
@testable import Vamos

/// 何もしていないときに CPU を起こさないこと、閉じたものがメモリに残らないこと
@MainActor @Suite(.serialized)
struct IdleAndLeakTests {
    // MARK: - ホバーの見張り

    @Test func ポインタも入力も止まったら見張りのタイマーを止め_入力で戻す() {
        let base = PointerWatch.runningTimers
        var checks = 0
        let watch = PointerWatch(interval: 0.3) { checks += 1 }
        watch.mouseLocation = { NSPoint(x: 10, y: 10) }
        watch.start()
        #expect(PointerWatch.runningTimers == base + 1)
        // 1 回目は前の位置がないので数えない。そのあと止まったままが続いたら休む
        for _ in 0...PointerWatch.quietLimit { watch.tick() }
        #expect(watch.isParked)
        #expect(PointerWatch.runningTimers == base)
        #expect(checks == PointerWatch.quietLimit + 1)
        // 入力が来たら、また確かめ始める
        watch.inputArrived()
        #expect(!watch.isParked && watch.isWatching)
        #expect(PointerWatch.runningTimers == base + 1)
        watch.stop()
        #expect(!watch.isWatching)
        #expect(PointerWatch.runningTimers == base)
    }

    @Test func ポインタが動いている間は休まない() {
        var x: CGFloat = 0
        let watch = PointerWatch(interval: 0.3) {}
        watch.mouseLocation = { x += 1; return NSPoint(x: x, y: 0) }
        watch.start()
        defer { watch.stop() }
        for _ in 0..<(PointerWatch.quietLimit * 3) { watch.tick() }
        #expect(!watch.isParked)
    }

    @Test func ホバーが外れたら見張りをやめ_ビューを捨てても残らない() {
        let base = PointerWatch.runningTimers
        weak var weakView: HoverView?
        do {
            let view = HoverView(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
            weakView = view
            view.isHovered = true
            #expect(view.watch.isWatching)
            view.isHovered = false
            #expect(!view.watch.isWatching)
            // ホバー中のまま捨てる
            view.isHovered = true
            #expect(PointerWatch.runningTimers == base + 1)
        }
        #expect(weakView == nil)
        #expect(PointerWatch.runningTimers == base)
    }

    // MARK: - 自動アンロードの確認

    @Test func 読み込み済みが上限以下なら上限の確認のタイマーを動かさない() {
        let f = RuntimeFixture()
        defer { f.tearDown() }
        f.runtime.startAutoUnload()
        #expect(!f.runtime.isLimitCheckScheduled)
        var ids: [UUID] = []
        for _ in 0..<UnloadPolicy.loadedLimit {
            let id = f.browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: false)
            f.runtime.preload(id)
            ids.append(id)
        }
        #expect(!f.runtime.isLimitCheckScheduled)
        let extra = f.browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: false)
        f.runtime.preload(extra)
        #expect(f.runtime.isLimitCheckScheduled)
        f.runtime.discard([extra], removeSavedState: true)
        #expect(!f.runtime.isLimitCheckScheduled)
    }

    // MARK: - ファビコン

    @Test func ファイルのないアイコンを描き直しのたびに読みに行かない() {
        let dir = FileManager.default.temporaryDirectory.appending(path: "VamosIdleIcons-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let favicons = FaviconStore(directory: dir)
        let url = URL(string: "https://no-icon.example/")!
        for _ in 0..<50 { #expect(favicons.image(for: url) == nil) }
        #expect(favicons.diskReads == 1)
    }

    // MARK: - 閉じたものが残らない

    @Test func サイドバーは閉じたタブとほかのSpaceの行を持ち続けない() {
        let dir = FileManager.default.temporaryDirectory.appending(path: "VamosLeakRows-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let browser = Browser(state: .initial())
        let outline = SidebarOutline(browser: browser.windowView, favicons: FaviconStore(directory: dir))
        let ids = (0..<50).map { _ in browser.openTab(url: URL(string: "https://example.com/")!, origin: .user, select: false) }
        outline.render()
        // 区切り線と「新しいタブ」の 2 行を足す
        #expect(outline.cachedRowCount == 52)
        for id in ids.dropFirst(10) { browser.closeTab(id) }
        outline.render()
        #expect(outline.cachedRowCount == 12)
        browser.createSpace(name: "B", color: "#3366ff", profileID: browser.activeSpace.profileID)
        outline.render()
        #expect(outline.cachedRowCount == 2)
    }

    /// 弱い参照が消えるまで待つ（WebKit は少し遅れて手放すことがある）
    private func released(_ object: () -> AnyObject?) async -> Bool {
        await waitUntil(timeout: .seconds(5)) { object() == nil }
    }

    @Test func 閉じたタブのWebViewとTabViewは残らない() async {
        let f = RuntimeFixture()
        defer { f.tearDown() }
        weak var webView: VamosWebView?
        weak var tabView: TabView?
        let id = await f.openLoaded()
        autoreleasepool {
            webView = f.runtime.webView(for: id)
            tabView = f.runtime.view(for: id)
            f.browser.closeTab(id)
        }
        #expect(await released { webView })
        #expect(await released { tabView })
    }

    @Test func アンロードしたタブのWebViewは残らない() async {
        let f = RuntimeFixture()
        defer { f.tearDown() }
        weak var webView: VamosWebView?
        let id = await f.openLoaded()
        autoreleasepool {
            webView = f.runtime.webView(for: id)
            f.runtime.unload([id])
        }
        #expect(await released { webView })
    }

    /// はじめの案内は窓いっぱいの WKWebView（動き続ける CSS）を持つので、閉じたら WebView ごと手放す
    @Test func 閉じたはじめの案内はWebViewごと残らない() async {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        weak var welcome: WelcomeView?
        weak var webView: WKWebView?
        autoreleasepool {
            let view = WelcomeView(currentColor: "#e8664a", isDefaultBrowser: false)
            host.addSubview(view)
            welcome = view
            webView = view.subviews.compactMap { $0 as? WKWebView }.first
            view.removeFromSuperview()
        }
        #expect(await released { welcome })
        #expect(await released { webView })
    }

    @Test func 閉じたコマンドバーとライブラリとSpaceの配色は残らない() async {
        let dir = FileManager.default.temporaryDirectory.appending(path: "VamosLeak-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let browser = Browser(state: .initial())
        browser.openTab(url: URL(string: "https://example.com/")!, origin: .user, select: true)
        let favicons = FaviconStore(directory: dir)
        let history = HistoryStore(file: nil)
        history.record(profileID: browser.activeSpace.profileID, url: URL(string: "https://example.com/a")!, title: "A", weight: 1)
        let downloads = DownloadManager()
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 1000, height: 700))
        weak var bar: CommandBarView?
        weak var library: LibraryView?
        weak var card: SpaceThemeOverlay?
        autoreleasepool {
            let b = CommandBarView(browser: browser.windowView, favicons: favicons, history: history.all(profileID: browser.activeSpace.profileID), mode: .newTab)
            host.addSubview(b)
            b.close()
            bar = b
            for category in [LibraryView.Category.history, .archive, .downloads] {
                let l = LibraryView(browser: browser.windowView, favicons: favicons, history: history, downloads: downloads, category: category)
                host.addSubview(l)
                l.close()
                library = l
            }
            let c = SpaceThemeOverlay(browser: browser.windowView, spaceID: browser.activeSpace.id)
            host.addSubview(c)
            c.close()
            card = c
        }
        #expect(await released { bar })
        #expect(await released { library })
        #expect(await released { card })
    }
}
