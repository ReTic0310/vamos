import AppKit
import CryptoKit
import Testing
import WebKit
@testable import Vamos

/// 安定性の監査（長く使い続けるときの増え方・メインの止まり・落ち方）。
/// 失敗するテストは見つけた問題の証拠。通るテストは確かめた結果。
/// 画面は出さない。データストアはメモリだけ、状態は一時フォルダ。キーチェーンに触れない（パスワードのサービス名は既定のまま＝Secure Enclave
/// の型で、組み立てではキーチェーンを読まない。保存・入力の流れは通さない）。ネットワークに出ない（about: と loadHTMLString だけ）
@MainActor @Suite(.serialized)
final class StabilityAuditTests {

    // MARK: - 道具

    /// 測った値を一時フォルダの vamos-stability.log に足す（テストの宿主の標準出力は xcodebuild に出ないため）
    static func log(_ line: String) {
        let url = FileManager.default.temporaryDirectory.appending(path: "vamos-stability.log")
        #if DEBUG
        let line = "[Debug] " + line
        #else
        let line = "[Release] " + line
        #endif
        let data = Data((line + "\n").utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }

    /// 中央値（ミリ秒）
    static func measure(_ label: String, runs: Int = 9, _ body: () throws -> Void) async rethrows -> Double {
        var samples: [Double] = []
        for _ in 0..<runs {
            await Task.yield()
            let start = ContinuousClock.now
            try body()
            samples.append(ms(ContinuousClock.now - start))
        }
        let sorted = samples.sorted()
        let median = sorted[sorted.count / 2]
        log("[stability] \(label): median \(String(format: "%.2f", median)) ms, max \(String(format: "%.2f", sorted.last ?? 0)) ms")
        return median
    }

    static func ms(_ d: Duration) -> Double {
        Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }

    /// 弱い参照が消えるまで待つ（WebKit は少し遅れて手放すことがある）
    private func released(_ object: () -> AnyObject?) async -> Bool {
        await waitUntil(timeout: .seconds(15)) { object() == nil }
    }

    /// about: だけのタブ（ネットワークに出ない）を、Space ごとに並べた状態。お気に入りなし、ピン留めは Space ごとに 10
    static func state(tabs n: Int, spaces: Int = 5, archive: Int = 1000) -> BrowserState {
        var state = BrowserState.initial()
        let profileID = state.profiles[0].id
        let date = Date()
        state.spaces = (0..<spaces).map { s in
            let pinned: [Node] = (0..<10).map { i in
                let url = URL(string: "about:blank#p\(s)-\(i)")!
                return .tab(Tab(id: UUID(), url: url, title: "ピン留め \(s)-\(i)", customTitle: nil, savedURL: url, lastActiveAt: date))
            }
            let tabs = (0..<(n / spaces)).map { i in
                Tab(id: UUID(), url: URL(string: "about:blank#t\(s)-\(i)")!, title: "タブの題名 \(s)-\(i) — Example Site", customTitle: nil,
                    savedURL: nil, lastActiveAt: date)
            }
            return Space(id: UUID(), name: "Space \(s)", color: SpaceColor.swatches[s % SpaceColor.swatches.count], profileID: profileID,
                         pinned: pinned, tabs: tabs, selectedTabID: tabs.first?.id, split: nil)
        }
        state.activeSpaceID = state.spaces[0].id
        state.archive = (0..<archive).map {
            ArchivedTab(url: URL(string: "https://old\($0).example/some/long/path?id=\($0)")!, title: "閉じたタブ \($0) — Example",
                        spaceID: state.spaces[0].id, archivedAt: date, closedByUser: true)
        }
        return state
    }

    /// 窓を組み立てる（画面には出さない）。`state` を先に保存場所へ書いてから AppSession を作る
    @MainActor final class Harness {
        let directory = FileManager.default.temporaryDirectory.appending(path: "VamosStability-\(UUID().uuidString)")
        let session: AppSession
        let manager: WindowManager

        init(state: BrowserState? = nil) throws {
            // 既定のサービス名で Secure Enclave の型にする（組み立てでキーチェーンを読まない）。なければ試さない
            try #require(SecureEnclave.isAvailable)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if let state {
                try StateCoding.encoder().encode(state).write(to: directory.appending(path: "state.json"))
            }
            session = AppSession(directory: directory, dataStores: .memory)
            // 検索候補を取りに行かない
            session.browser.updateSettings { $0.suggestions = false }
            manager = WindowManager(session: session, favicons: FaviconStore(directory: directory.appending(path: "icons")))
            manager.showsWindows = false
            manager.restoreWindows()
        }

        var browser: Browser { session.browser }
        var runtime: TabRuntime { session.runtime }

        func tearDown() {
            manager.isTerminating = true
            for controller in manager.controllers { controller.window?.close() }
            runtime.discard(browser.state.spaces.flatMap { $0.tabs.map(\.id) + $0.pinned.flatMap(\.allTabs).map(\.id) }, removeSavedState: true)
            session.store.waitForWrites()
            session.history.flush()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func blank(_ tag: String) -> URL { URL(string: "about:blank#\(tag)")! }

    // MARK: - 1. 閉じたタブの WebView が残らないか（窓に載せたあと）

    /// 確かめ：ふつうに表示して閉じたタブは、WebView・TabView とも手放す
    @Test func 表示して閉じたタブはWebViewもTabViewも残らない() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let a = h.manager.controllers[0]
        let keep = a.model.openTab(url: blank("keep"), origin: .user, select: true)
        weak var webView: VamosWebView?
        weak var tabView: TabView?
        autoreleasepool {
            let x = a.model.openTab(url: blank("x"), origin: .user, select: true)
            webView = h.runtime.webView(for: x)
            tabView = h.runtime.view(for: x)
            #expect(webView?.window === a.window)
            a.model.closeTab(x)
        }
        #expect(a.model.selectedTabID == keep)
        #expect(await released { webView })
        #expect(await released { tabView })
    }

    /// 問題：分割で並べていたタブを閉じると、窓が使い回す分割の板（SplitContentView の leftView・rightView）が
    /// 閉じたタブの TabView と WKWebView を強く持ち続ける。ページはプロセスごと生き、スクリプトも動き続ける
    @Test func 分割で並べていたタブを閉じても_WebViewとTabViewが分割の板に残る() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let a = h.manager.controllers[0]
        let x = a.model.openTab(url: blank("left"), origin: .user, select: true)
        let y = a.model.openTab(url: blank("right"), origin: .user, select: true)
        #expect(a.model.makeSplit(left: x, right: y))
        // テスト自身が WebView を持ち続けないよう、強い参照はこの中だけにする（Swift の変数は囲みの終わりまで生きる）
        do {
            let right = try #require(h.runtime.webView(for: y))
            #expect(right.window === a.window)
            _ = await waitUntil { !right.isLoading }
            // 閉じたあとも動いているか確かめるための時計
            right.loadHTMLString("<script>window.ticks = 0; setInterval(() => window.ticks++, 50)</script>", baseURL: nil)
            _ = await waitUntil { right.url != nil && !right.isLoading }
        }

        weak var webView: VamosWebView?
        weak var tabView: TabView?
        autoreleasepool {
            webView = h.runtime.webView(for: y)
            tabView = h.runtime.view(for: y)
            a.model.closeTab(y)
        }
        #expect(h.browser.state.tab(y) == nil)
        #expect(h.runtime.webView(for: y) == nil, "TabRuntime は手放している")
        let webViewReleased = await released { webView }
        let tabViewReleased = await released { tabView }
        #expect(webViewReleased, "閉じたタブの WKWebView が残っている（MainWindowController.splitContent → SplitContentView.rightView → TabView → VamosWebView）")
        #expect(tabViewReleased, "閉じたタブの TabView が残っている")
        // 残っていれば、閉じたページのスクリプトが動き続けている証拠を取る
        if let zombie = webView {
            let before = (try? await runJS(zombie, "return window.ticks")) as? Int ?? -1
            try? await Task.sleep(for: .seconds(2.5))
            let after = (try? await runJS(zombie, "return window.ticks")) as? Int ?? -1
            Self.log("[stability] closed split tab still alive: ticks \(before) -> \(after), window=\(String(describing: zombie.window)), superview=\(String(describing: zombie.superview))")
            #expect(after <= before, "閉じたタブのページのタイマーが動き続けている（\(before) → \(after)）")
        }
    }

    /// 問題：分割を解いてからアンロード（自動アンロード・メモリ逼迫）しても、分割の板が WebView を持ち続けるのでメモリが空かない。
    /// 選び直すと 2 つ目の WebView が作られ、同じタブのページが 2 つ生きる
    @Test func 分割を解いたあとアンロードしたタブのWebViewが残り_選び直すと同じタブのWebViewが2つになる() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let a = h.manager.controllers[0]
        let x = a.model.openTab(url: blank("left"), origin: .user, select: true)
        let y = a.model.openTab(url: blank("right"), origin: .user, select: true)
        #expect(a.model.makeSplit(left: x, right: y))
        a.model.unsplit()
        let z = a.model.openTab(url: blank("other"), origin: .user, select: true)
        #expect(a.model.selectedTabID == z)
        #expect(!h.browser.isDisplayed(y))

        weak var unloaded: VamosWebView?
        autoreleasepool {
            unloaded = h.runtime.webView(for: y)
            h.runtime.unload([y])
        }
        #expect(h.runtime.webView(for: y) == nil, "TabRuntime はアンロードした")
        let freed = await released { unloaded }
        #expect(freed, "アンロードしたタブの WKWebView が分割の板に残り、メモリが空かない")

        a.model.selectTab(y)
        let fresh = try #require(h.runtime.webView(for: y))
        if let unloaded {
            #expect(fresh === unloaded, "同じタブの WKWebView が 2 つ生きている（新しいものと、分割の板に残った古いもの）")
            // 残った古いものは、まだ TabRuntime を移動の相手にしていて、同じタブ ID を名乗る（tabID(of:) は今の WebView か確かめない）。
            // 古いページが移ると（自動の再読み込み・リダイレクト・ページのスクリプト）、表示中のタブの URL が書き換わる
            _ = await waitUntil { !fresh.isLoading }
            unloaded.loadHTMLString("<p>zombie</p>", baseURL: URL(string: "https://zombie.example/")!)
            _ = await waitUntil(timeout: .seconds(5)) { h.browser.state.tab(y)?.url.host() == "zombie.example" }
            let url = h.browser.state.tab(y)?.url
            #expect(url?.host() != "zombie.example", "アンロードした古い WebView の移動で、表示中のタブの URL が \(url?.absoluteString ?? "nil") に書き換わった")
        }
    }

    /// 確かめ：ページが開いた窓（window.open）を閉じたら、WebView・TabView とも手放す
    @Test func ページが開いた窓を閉じたらWebViewもTabViewも残らない() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let a = h.manager.controllers[0]
        let opener = a.model.openTab(url: blank("opener"), origin: .user, select: true)
        let openerView = try #require(h.runtime.webView(for: opener))
        _ = await waitUntil { !openerView.isLoading }
        openerView.loadHTMLString("<p>app</p>", baseURL: URL(string: "https://app.example/"))
        _ = await waitUntil { openerView.url?.host() == "app.example" && !openerView.isLoading }
        _ = try await runJS(openerView, "window.open('about:blank'); return true")
        let popup = try #require(await waitUntil { a.model.selectedTabID != opener } ? a.model.selectedTabID : nil)
        weak var webView: VamosWebView?
        weak var tabView: TabView?
        autoreleasepool {
            webView = h.runtime.webView(for: popup)
            tabView = h.runtime.view(for: popup)
        }
        #expect(webView != nil)
        // ページから window.close()
        if let webView { _ = try? await runJS(webView, "window.close(); return true") }
        #expect(await waitUntil { h.browser.state.tab(popup) == nil })
        #expect(a.model.selectedTabID == opener)
        #expect(await released { webView })
        #expect(await released { tabView })
    }

    /// 確かめ：プライベートウィンドウを閉じたら、窓・実行環境・WebView・TabView とも手放す
    @Test func プライベートウィンドウを閉じたら窓もWebViewも残らない() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        weak var controller: MainWindowController?
        weak var window: NSWindow?
        weak var privateSession: PrivateSession?
        weak var webView: VamosWebView?
        weak var tabView: TabView?
        weak var root: NSView?
        try await {
            let c = h.manager.newPrivateWindow()
            let s = try #require(h.manager.privateSession(of: c))
            let id = s.browser.openTab(url: blank("private"), origin: .user, select: true)
            let w = try #require(s.runtime.webView(for: id))
            _ = await waitUntil { !w.isLoading }
            w.loadHTMLString("<p>secret</p>", baseURL: URL(string: "https://private.example/"))
            _ = await waitUntil { w.url?.host() == "private.example" && !w.isLoading }
            controller = c
            window = c.window
            privateSession = s
            webView = w
            tabView = s.runtime.view(for: id)
            root = c.window?.contentView
            // 閉じる処理が自動解放に預けた参照は、アプリでは RunLoop の 1 周ごとに手放す。全体のテストでは並ぶテストの仕事が
            // メインに続き、RunLoop が回らないまま預けた参照が残るので、ここで手放す（アプリの動きと同じにする）
            autoreleasepool { c.window?.close() }
        }()
        #expect(await released { privateSession })
        #expect(await released { controller })
        let windowReleased = await released { window }
        let state = window.map { w in
            "visible=\(w.isVisible) inApp=\(NSApp.windows.contains { $0 === w }) rc=\(CFGetRetainCount(w)) "
                + "delegate=\(String(describing: w.delegate)) content=\(String(describing: w.contentView.map { type(of: $0) })) "
                + "controller=\(String(describing: w.windowController)) sheets=\(w.sheets.count) parent=\(String(describing: w.parent))"
        } ?? ""
        // 中身（サイドバー・タブの題名）は必ず手放す
        #expect(await released { root }, "閉じた窓の中身が残っている")
        // 窓そのものは、テスト全体を -only-testing なしで流したときだけ AppKit が持ち続ける（NSApp.windows に残り、
        // 持ち主の窓の制御も delegate もない。一部のテストを選んで流すと、全部のファイルを選んでも手放す）。中身は手放すので既知の問題とする
        withKnownIssue("テスト全体のときだけ AppKit が閉じた NSWindow を持ち続ける", isIntermittent: true) {
            #expect(windowReleased, "閉じた窓が残っている：\(state)")
        }
        #expect(await released { webView })
        #expect(await released { tabView })
    }

    // MARK: - 2. タブ ID ごとの記録が閉じたあとも残るか

    /// 問題：TabDisplay（同じタブを複数の窓が表示するときの持ち主）は、閉じたタブの記録を消さない。
    /// `tabsRemoved` はどこからも呼ばれていない。選んだタブの数だけ増え続ける
    @Test func 閉じたタブの持ち主の記録がTabDisplayに残り続ける() {
        let browser = Browser(state: .initial())
        var ids: [UUID] = []
        for i in 0..<300 { ids.append(browser.openTab(url: blank("t\(i)"), origin: .user, select: true)) }
        for id in ids { browser.closeTab(id) }
        #expect(ids.allSatisfy { browser.state.tab($0) == nil })
        let left = ids.filter { browser.display.owner(of: $0, wants: { _ in true }) != nil }.count
        #expect(left == 0, "閉じたタブ \(left) 個の記録が TabDisplay.owners に残っている")
    }

    /// 問題（軽）：ページの通知の記録（tag のない通知ごと）と、通知の数を数える記録（タブごと）は、タブを閉じても消えない。
    /// ページが close を呼ばない限り、出した通知の数だけ増え続ける
    @Test func 閉じたタブの通知の記録がNotificationServiceに残り続ける() async {
        let browser = Browser(state: .initial())
        let origin = "https://chat.example.com"
        let center = FakeNotificationCenter()
        let service = NotificationService(browser: browser, center: center)
        var ids: [UUID] = []
        for i in 0..<50 { ids.append(browser.openTab(url: blank("chat\(i)"), origin: .user, select: true)) }
        let profileID = browser.state.profiles[0].id
        browser.setPermission(profileID: profileID, origin: origin, kinds: [.notifications], decision: .allow)
        for (i, id) in ids.enumerated() {
            for n in 0..<4 {
                _ = await service.handle(["type": "show", "id": "n\(i)-\(n)", "title": "新着", "silent": true], isMainFrame: true, tabID: id,
                                         origin: origin, host: "chat.example.com")
            }
        }
        #expect(center.posted.count == 200)
        for id in ids { browser.closeTab(id) }
        func count(_ label: String) -> Int {
            (Mirror(reflecting: service).children.first { $0.label == label }?.value as? any Collection)?.count ?? -1
        }
        let delivered = count("delivered")
        let recentShows = count("recentShows")
        #expect(delivered == 0, "閉じたタブの通知の記録 \(delivered) 件が NotificationService.delivered に残っている")
        #expect(recentShows == 0, "閉じたタブ \(recentShows) 個の通知の数の記録が NotificationService.recentShows に残っている")
    }

    /// 問題（軽）：Space を消しても、ページが開いたタブの「開いた元」の記録（Browser.openers）は消えない
    @Test func Spaceを消してもページが開いたタブの開いた元の記録が残る() {
        let browser = Browser(state: .initial())
        let home = browser.state.spaces[0].id
        let space = browser.createSpace(name: "B", color: SpaceColor.swatches[1], profileID: browser.state.profiles[0].id)
        let opener = browser.openTab(url: blank("opener"), origin: .user, select: true)
        let child = browser.openTab(url: blank("child"), origin: .page(opener: opener), select: false)
        browser.switchSpace(home)
        browser.deleteSpace(space)
        #expect(browser.state.tab(child) == nil)
        #expect(!browser.isOpenedByPage(child), "消した Space のタブの openers の記録が残っている")
    }

    // MARK: - 3. ページのプロセスが落ちたとき

    /// 問題：表示中のタブのページが 10 秒より長い間隔で落ち続けると（メモリを食うページが jetsam で何度も落とされるなど）、
    /// 毎回自動で読み込み直し、エラーで止まらない（Safari・Chrome は繰り返し落ちたら止めて知らせる）
    @Test func 表示中のタブが11秒ごとに落ちると読み込み直しを繰り返し止まらない() async throws {
        let f = RuntimeFixture()
        defer { f.tearDown() }
        let shown = await f.openLoaded(select: true)
        let webView = try #require(f.runtime.webView(for: shown))
        let view = try #require(f.runtime.view(for: shown))
        var reloads = 0
        for _ in 0..<8 {
            f.clock += 11
            f.runtime.webViewWebContentProcessDidTerminate(webView)
            if !view.isShowingError { reloads += 1 }
        }
        Self.log("[stability] displayed tab crashing every 11 s: auto-reloaded \(reloads) of 8 times in 88 s")
        #expect(reloads <= 2, "88 秒のうちに 8 回落ちて、\(reloads) 回とも自動で読み込み直した（止まらない）")
    }

    /// 確かめ：裏の 12 枚（読み込み済みの上限）のプロセスが一度に落ちても（スリープ明けなど）、アンロードにしてタブは残し、
    /// メインの時間は短い。読み込み直しは表示中のタブだけ
    @Test func 裏のタブのプロセスが一度に落ちてもアンロードにするだけで速い() async throws {
        let f = RuntimeFixture()
        defer { f.tearDown() }
        let shown = await f.openLoaded(select: true)
        var back: [UUID] = []
        for _ in 0..<UnloadPolicy.loadedLimit { back.append(await f.openLoaded()) }
        let webViews = back.compactMap { f.runtime.webView(for: $0) }
        #expect(webViews.count == back.count)
        let start = ContinuousClock.now
        for webView in webViews { f.runtime.webViewWebContentProcessDidTerminate(webView) }
        let elapsed = Self.ms(ContinuousClock.now - start)
        Self.log("[stability] crash storm of \(webViews.count) background tabs: \(String(format: "%.1f", elapsed)) ms on main")
        #expect(back.allSatisfy { !f.isLoaded($0) && f.browser.state.tab($0) != nil })
        #expect(f.isLoaded(shown))
        #expect(elapsed < 250)
    }

    // MARK: - 4. メインの止まり

    /// 150 タブ（5 Space、ピン留め 50）、窓 2 枚。題名の変更（ページが題名を変えるたび）と、タブの切り替えのメインの時間
    @Test func タブ150_窓2枚での題名の変更とタブの切り替えのメインの時間() async throws {
        let h = try Harness(state: Self.state(tabs: 150))
        defer { h.tearDown() }
        let a = h.manager.controllers[0]
        let b = h.manager.newWindow()
        b.model.switchSpace(h.browser.state.spaces[1].id)
        // 外部リンクの振り分けが学ぶ途中のページ（ふだんは確定したページごとにある）
        for space in h.browser.state.spaces {
            for tab in space.tabs { h.session.routing.pageCommitted(tab.id, url: URL(string: "https://site.example/\(tab.id.uuidString)")!) }
        }
        let tabs = h.browser.state.spaces[0].tabs.map(\.id)
        // 2 つを読み込んでおく（切り替えで WebView を作る分は測らない）
        a.model.selectTab(tabs[1])
        a.model.selectTab(tabs[0])
        var i = 0
        let title = await Self.measure("title change, 150 tabs, 2 windows (full .changed path)", runs: 21) {
            i += 1
            h.browser.pageTitleChanged(tabs[5], title: "(\(i)) 新着 — Example")
        }
        var flip = false
        let select = await Self.measure("tab switch between 2 loaded tabs, 150 tabs, 2 windows", runs: 21) {
            flip.toggle()
            a.model.selectTab(flip ? tabs[1] : tabs[0])
        }
        #expect(title < 16, "題名の変更 1 回でメインを \(String(format: "%.1f", title)) ms 使う（150 タブ・窓 2 枚）")
        #expect(select < 16, "タブの切り替え 1 回でメインを \(String(format: "%.1f", select)) ms 使う（150 タブ・窓 2 枚）")
    }

    /// 題名を 200ms ごとに変えるページ（未読数・時計・再生時間を題名に出すサイト）があると、state.json を何回書くか。
    /// 1 回の書き込みは state.json と写しの 2 つ（それぞれ F_FULLFSYNC）
    @Test func 題名を変え続けるページでstate_jsonを書く回数() async throws {
        let h = try Harness(state: Self.state(tabs: 150))
        defer { h.tearDown() }
        let id = h.browser.state.spaces[0].tabs[3].id
        let file = h.session.store.stateURL
        func stamp() -> String? {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path) else { return nil }
            return "\(attributes[.systemFileNumber] ?? 0)-\((attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
        }
        h.session.store.waitForWrites()
        var last = stamp()
        var writes = 0
        let start = ContinuousClock.now
        var n = 0
        while ContinuousClock.now - start < .seconds(5) {
            n += 1
            if n % 10 == 0 { h.browser.pageTitleChanged(id, title: "残り \(n / 10) 秒") }
            try? await Task.sleep(for: .milliseconds(20))
            let now = stamp()
            if now != last { writes += 1; last = now }
        }
        h.session.store.waitForWrites()
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
        // 書き込み 1 回の重さ（エンコード・読み戻し・state.json と写しの F_FULLFSYNC）。メインの外で行う
        let store = StateStore(directory: h.directory.appending(path: "measure"))
        let state = h.browser.state
        let job = await Self.measure("one state save job (encode+verify+2x F_FULLFSYNC), 150 tabs + 1000 archive", runs: 7) {
            store.saveNow(state)
        }
        let perDay = Double(writes) / 5 * 86_400 * Double(size * 2) / 1_073_741_824
        Self.log("[stability] retitling page: \(writes) state writes in 5 s, \(size / 1024) KB each (x2 with mirror), job \(String(format: "%.1f", job)) ms off-main => \(String(format: "%.1f", perDay)) GB/day")
        #expect(writes <= 2, "題名を変え続けるページで、5 秒に state.json を \(writes) 回（1 回 \(size / 1024) KB × 2、F_FULLFSYNC × 2）書いた。1 日に約 \(String(format: "%.0f", perDay)) GB")
    }

    /// 履歴 10 万件（1 年分の多めの利用者。Arc からの取り込みでも初日から届く）。起動の直後に最初のページが確定すると、
    /// メインは裏の読み込みが終わるまで待つ
    @Test func 履歴10万件_起動直後の最初の記録でメインが待つ時間() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "VamosStabilityHistory-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "history.sqlite")
        let profile = UUID()
        let now = Date()
        await PerformanceTests.makeHistoryFile(file, profile: profile, now: now)
        let footprintBefore = PerformanceTests.footprintMB()
        var start = ContinuousClock.now
        let store = HistoryStore(file: file, now: now)
        let initMS = Self.ms(ContinuousClock.now - start)
        start = ContinuousClock.now
        store.record(profileID: profile, url: URL(string: "https://first.example/")!, title: "最初のページ", weight: 1)
        let firstUse = Self.ms(ContinuousClock.now - start)
        let footprint = PerformanceTests.footprintMB() - footprintBefore
        Self.log("[stability] history 100k: init on main \(String(format: "%.0f", initMS)) ms, first record waits \(String(format: "%.0f", firstUse)) ms, +\(String(format: "%.0f", footprint)) MB")
        store.flush()
        // 起動に 1 回だけなので 16ms ではなく、目に見える引っかかり（100ms）を目安にする（E-4 の直しのあと 0ms を測った）
        #expect(initMS + firstUse < 100, "起動直後の最初の記録までにメインが \(String(format: "%.0f", initMS + firstUse)) ms 止まる（開く \(String(format: "%.0f", initMS)) + 読み込み待ち \(String(format: "%.0f", firstUse))）")
    }

    /// 履歴 2 万件・10 万件でコマンドバー（⌘T）を開き、1 文字ずつ打つ。開くとき・打つたびのメインの時間
    @Test(arguments: [20_000, 100_000]) func 履歴の件数ごとの_コマンドバーを開いて打つごとのメインの時間(entries: Int) async throws {
        let now = Date()
        let history = PerformanceTests.history(entries, now: now)
        let browser = Browser(state: Self.state(tabs: 150))
        browser.updateSettings { $0.suggestions = false }
        let dir = FileManager.default.temporaryDirectory.appending(path: "VamosStabilityBar-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let favicons = FaviconStore(directory: dir)
        let window = offscreenWindow()
        defer { window.close() }
        var bar: CommandBarView?
        let open = await Self.measure("command bar open (\(entries) history)", runs: 5) {
            bar?.removeFromSuperview()
            let view = CommandBarView(browser: browser.windowView, favicons: favicons, history: history, mode: .newTab)
            view.frame = window.contentView!.bounds
            window.contentView!.addSubview(view)
            view.focus()
            bar = view
        }
        let view = try #require(bar)
        func find(_ v: NSView) -> NSTextField? {
            if let f = v as? NSTextField, f.accessibilityIdentifier() == "commandBar.field" { return f }
            return v.subviews.lazy.compactMap(find).first
        }
        let field = try #require(find(view))
        let editor = try #require(field.currentEditor() as? NSTextView)
        var perKey: [Double] = []
        for character in "example" {
            let start = ContinuousClock.now
            editor.insertText(String(character), replacementRange: editor.selectedRange())
            perKey.append(Self.ms(ContinuousClock.now - start))
            await Task.yield()
        }
        let first = perKey[0]
        let rest = perKey.dropFirst().sorted()[perKey.count / 2 - 1]
        Self.log("[stability] command bar \(entries) history: open \(String(format: "%.0f", open)) ms, keystrokes \(perKey.map { String(format: "%.0f", $0) }.joined(separator: ", ")) ms")
        #expect(field.stringValue.hasPrefix("example"))
        // 測るのは Debug の組み立てで、ほかのテストと並んで動く（1 文字目は 20k 件で 19〜20ms を測った。索引の前は 210ms）。
        // 2 フレーム（33ms）を超えたら退行とする
        let frameBudget = 33.0
        #expect(open < frameBudget, "履歴 \(entries) 件で、⌘T を開くのにメインを \(String(format: "%.0f", open)) ms 使う")
        #expect(first < frameBudget, "履歴 \(entries) 件で、最初の 1 文字でメインを \(String(format: "%.0f", first)) ms 使う")
        #expect(rest < frameBudget, "履歴 \(entries) 件で、2 文字目からも 1 文字ごとにメインを \(String(format: "%.0f", rest)) ms 使う")
    }
}
