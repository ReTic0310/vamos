import AppKit
import Testing
import WebKit
@testable import Vamos

/// ウィンドウを実際に組み立てて試す（9.16、9.17）。画面には出さない（showsWindows = false）。
/// 状態は一時フォルダ、データストアはメモリだけ、キーチェーンは毎回別のサービス名（利用者のデータには触れない）
@MainActor @Suite(.serialized)
final class WindowManagerTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "VamosWindows-\(UUID().uuidString)")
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

    private var browser: Browser { session.browser }
    private var runtime: TabRuntime { session.runtime }

    /// WebKit は WebView とデータストアを少し遅れて手放すことがある
    private func released(_ object: () -> AnyObject?) async -> Bool {
        await waitUntil(timeout: .seconds(20)) { object() == nil }
    }

    /// 窓の中の写し
    private func snapshot(in controller: MainWindowController) -> TabSnapshotView? {
        func find(_ view: NSView) -> TabSnapshotView? {
            if let snapshot = view as? TabSnapshotView { return snapshot }
            return view.subviews.lazy.compactMap(find).first
        }
        return controller.window?.contentView.flatMap(find)
    }

    private func click(_ view: NSView) {
        let event = NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                       context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        view.mouseDown(with: event)
    }

    // MARK: - ふだんのウィンドウ

    @Test func 前回のウィンドウを1つ戻す() {
        #expect(manager.controllers.count == 1)
        #expect(manager.controllers[0].windowID == browser.focusedWindowID)
    }

    @Test func 同じタブの本物のWeb表示は1つのウィンドウにだけ載り_ほかは写しになる() throws {
        let a = manager.controllers[0]
        let x = a.model.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let b = manager.newWindow()
        #expect(manager.controllers.count == 2)
        #expect(b.model.selectedTabID == nil)
        let webView = try #require(runtime.webView(for: x))
        #expect(webView.window === a.window)
        #expect(a.snapshotTabIDs.isEmpty)

        // B でも x を選ぶ：B が本物を持ち、A は写し
        b.model.selectTab(x)
        #expect(webView.window === b.window)
        #expect(a.snapshotTabIDs == [x])
        #expect(b.snapshotTabIDs.isEmpty)
        #expect(snapshot(in: a)?.tabID == x)
        #expect(snapshot(in: b) == nil)

        // A の写しを押す：本物が A へ移り、B が写しになる
        click(try #require(snapshot(in: a)))
        #expect(webView.window === a.window)
        #expect(a.snapshotTabIDs.isEmpty)
        #expect(b.snapshotTabIDs == [x])

        // A がほかのタブへ移ると、B が自動で本物を持つ
        a.model.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        #expect(webView.window === b.window)
        #expect(b.snapshotTabIDs.isEmpty)
    }

    @Test func どのタブのWeb表示も2つのウィンドウに同時には載らない() {
        let a = manager.controllers[0]
        let tabs = (0..<3).map { _ in a.model.openTab(url: URL(string: "about:blank")!, origin: .user, select: true) }
        let b = manager.newWindow()
        let c = manager.newWindow()
        var random = SystemRandomNumberGenerator()
        for _ in 0..<60 {
            let controller = [a, b, c].randomElement(using: &random)!
            let id = tabs.randomElement(using: &random)!
            if Bool.random(using: &random) { controller.model.selectTab(id) } else if controller.model.selectedTabID == id { controller.model.claim(id) }
            for id in tabs {
                let windows = [a, b, c].filter { $0.model.selectedTabID == id }
                let live = windows.filter { runtime.webView(for: id)?.window === $0.window }
                // 選んでいるウィンドウがあれば、本物はそのうちちょうど 1 つ。残りは写し
                #expect(live.count == (windows.isEmpty ? 0 : 1))
                #expect(windows.filter { $0.snapshotTabIDs.contains(id) }.count == max(0, windows.count - 1))
            }
        }
    }

    @Test func ほかのウィンドウでタブを閉じたら_選んでいたウィンドウは空になる() {
        let a = manager.controllers[0]
        let x = a.model.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        a.model.openTab(url: URL(string: "about:blank#2")!, origin: .user, select: false)
        let b = manager.newWindow()
        b.model.selectTab(x)
        b.model.closeTab(x)
        #expect(a.model.selectedTabID == nil)
        #expect(a.snapshotTabIDs.isEmpty)
        #expect(b.model.selectedTabID != nil)
    }

    @Test func ウィンドウを閉じるとタブは残し_ウィンドウの部品は残らない() async {
        let a = manager.controllers[0]
        let x = a.model.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        weak var closed: MainWindowController?
        weak var closedWindow: NSWindow?
        autoreleasepool {
            let b = manager.newWindow()
            b.model.selectTab(x)
            closed = b
            closedWindow = b.window
            b.window?.close()
        }
        #expect(manager.controllers.count == 1)
        #expect(browser.state.windows.count == 1)
        #expect(browser.state.tab(x) != nil)
        // 本物は残ったウィンドウへ戻る
        #expect(runtime.webView(for: x)?.window === a.window)
        #expect(await released { closed })
        #expect(await released { closedWindow })
    }

    @Test func 最後のウィンドウを閉じてもアプリは動き続け_Dockから開き直せる() {
        let a = manager.controllers[0]
        let x = a.model.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        a.window?.close()
        #expect(manager.controllers.isEmpty)
        #expect(browser.state.windows.isEmpty)
        #expect(browser.state.tab(x) != nil)
        manager.reopen()
        #expect(manager.controllers.count == 1)
        #expect(manager.controllers[0].model.selectedTabID == x)
        #expect(runtime.webView(for: x)?.window === manager.controllers[0].window)
    }

    @Test func 終了するときに閉じたウィンドウは次の起動で戻す() {
        let a = manager.controllers[0]
        let b = manager.newWindow()
        manager.isTerminating = true
        b.window?.close()
        a.window?.close()
        #expect(browser.state.windows.count == 2)
        session.saveEverything()
        let next = AppSession(directory: directory, dataStores: .memory, passwordService: service)
        #expect(Set(next.browser.state.windows.map(\.id)) == [a.windowID, b.windowID])
    }

    @Test func 開いたページからのタブは開いた元のウィンドウに出る() {
        let a = manager.controllers[0]
        let x = a.model.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let b = manager.newWindow()
        let child = browser.openTab(url: URL(string: "about:blank#child")!, origin: .page(opener: x), select: true)
        #expect(a.model.selectedTabID == child)
        #expect(b.model.selectedTabID == nil)
    }

    // MARK: - 外から開くリンク

    @Test func ほかのアプリのリンクはプライベートでない前のウィンドウに開く() async {
        let normal = manager.controllers[0]
        let privateWindow = manager.newPrivateWindow()
        #expect(manager.frontController === privateWindow)
        #expect(manager.windowForExternalLinks() === normal)
        await manager.openExternal([URL(string: "https://external.example/")!])
        #expect(normal.model.selectedTab?.url.host() == "external.example")
        #expect(manager.privateSession(of: privateWindow)?.browser.state.spaces.flatMap(\.tabs).isEmpty == true)
        // ふだんのウィンドウがなければ、新しく開く（プライベートには開かない）
        normal.window?.close()
        let opened = manager.windowForExternalLinks()
        #expect(!opened.isPrivate)
        #expect(opened !== privateWindow)
    }

    @Test func ほかのアプリのリンクは前のウィンドウの今のSpaceに開き_ほかのウィンドウを変えない() async {
        let a = manager.controllers[0]
        let other = browser.createSpace(name: "仕事", color: SpaceColor.swatches[1], profileID: browser.state.profiles[0].id)
        a.model.switchSpace(browser.state.spaces[0].id)
        let b = manager.newWindow()
        b.model.switchSpace(other)
        #expect(manager.windowForExternalLinks() === b)
        // Browser の今のウィンドウが A でも、開くのは前のウィンドウ（B）
        a.model.focus()
        await manager.openExternal([URL(string: "https://one.example/")!, URL(string: "https://two.example/")!])
        #expect(b.model.selectedTab?.url.host() == "two.example")
        #expect(b.model.activeSpace.id == other)
        #expect(b.model.activeSpace.tabs.count == 2)
        #expect(a.model.selectedTabID == nil)
        #expect(a.model.activeSpace.id == browser.state.spaces[0].id)
    }

    // MARK: - プライベートウィンドウ（9.17）

    /// プライベートのタブで、https のページを開いたことにする（ネットワークには出ない）
    private func openPrivatePage(_ privateSession: PrivateSession, host: String) async throws -> (UUID, WKWebView) {
        let id = privateSession.browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let webView = try #require(privateSession.runtime.webView(for: id))
        _ = await waitUntil { !webView.isLoading }
        webView.loadHTMLString("<title>秘密</title><p>private</p>", baseURL: URL(string: "https://\(host)/secret-page"))
        #expect(await waitUntil { webView.url?.host() == host && !webView.isLoading })
        return (id, webView)
    }

    @Test func プライベートのデータストアはメモリだけで_閉じたら手放す() async throws {
        weak var store: WKWebsiteDataStore?
        weak var privateRuntime: TabRuntime?
        try await {
            let window = manager.newPrivateWindow()
            let privateSession = try #require(manager.privateSession(of: window))
            #expect(window.isPrivate)
            #expect(privateSession.runtime.isPrivate)
            _ = try await openPrivatePage(privateSession, host: "private-store.example")
            let stores = privateSession.runtime.createdDataStores
            #expect(stores.count == 1)
            #expect(stores.allSatisfy { !$0.isPersistent })
            #expect(!runtime.createdDataStores.contains { $0 === stores[0] })
            store = stores[0]
            privateRuntime = privateSession.runtime
            window.window?.close()
            #expect(manager.privateSession(of: window) == nil)
            #expect(privateSession.runtime.loadedTabIDs.isEmpty)
        }()
        // Vamos の側（実行環境・ウィンドウ）は確かに手放す
        #expect(await released { privateRuntime })
        // データストアそのものは WebKit が裏のプロセスを畳むまで持つことがあり、テストが混んでいると 20 秒を超えることがある
        await withKnownIssue("WebKit がデータストアを手放すのが遅れることがある", isIntermittent: true) {
            #expect(await released { store })
        }
    }

    @Test func プライベートとふだんのプロファイルはCookieを共にしない() async throws {
        let window = manager.newPrivateWindow()
        let privateSession = try #require(manager.privateSession(of: window))
        let (_, privateWebView) = try await openPrivatePage(privateSession, host: "cookie.example")
        _ = try await privateWebView.callAsyncJavaScript("document.cookie = 'secret=private; path=/'", contentWorld: .page)

        let normal = manager.controllers.first { !$0.isPrivate }!
        let id = normal.model.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let normalWebView = try #require(runtime.webView(for: id))
        _ = await waitUntil { !normalWebView.isLoading }
        normalWebView.loadHTMLString("<p>normal</p>", baseURL: URL(string: "https://cookie.example/"))
        #expect(await waitUntil { normalWebView.url?.host() == "cookie.example" && !normalWebView.isLoading })
        _ = try await normalWebView.callAsyncJavaScript("document.cookie = 'shared=normal; path=/'", contentWorld: .page)

        let privateStore = try #require(privateSession.runtime.createdDataStores.first)
        let normalStore = try #require(runtime.createdDataStores.first)
        #expect(await waitUntil { await privateStore.httpCookieStore.allCookies().contains { $0.name == "secret" } })
        #expect(await waitUntil { await normalStore.httpCookieStore.allCookies().contains { $0.name == "shared" } })
        #expect(await !normalStore.httpCookieStore.allCookies().contains { $0.name == "secret" })
        #expect(await !privateStore.httpCookieStore.allCookies().contains { $0.name == "shared" })
        // ページから見ても分かれている
        #expect(try await normalWebView.callAsyncJavaScript("return document.cookie", contentWorld: .page) as? String == "shared=normal")
        #expect(try await privateWebView.callAsyncJavaScript("return document.cookie", contentWorld: .page) as? String == "secret=private")
    }

    @Test func プライベートのものはディスクに何も書かない() async throws {
        let before = Set(files())
        let window = manager.newPrivateWindow()
        let privateSession = try #require(manager.privateSession(of: window))
        let (id, webView) = try await openPrivatePage(privateSession, host: "private-secret.example")
        // サイトの拡大率を変える（プライベートでは覚えない）
        privateSession.runtime.changeZoom(id, .zoomIn)
        #expect(webView.pageZoom > 1)
        #expect(privateSession.browser.state.profiles.allSatisfy { $0.zoom == nil })
        #expect(browser.state.profiles.allSatisfy { $0.zoom == nil })
        // 開いたページの記録・アイコン・タブの状態・終了時の保存
        privateSession.favicons.pageDidFinish(webView)
        privateSession.runtime.saveAllInteractionStates()
        privateSession.runtime.discard([id], removeSavedState: false)
        manager.recordFrames()
        session.saveEverything()
        window.window?.close()
        session.saveEverything()

        #expect(browser.state.spaces.flatMap(\.tabs).allSatisfy { $0.id != id })
        #expect(browser.state.windows.count == 1)
        #expect(session.history.all(profileID: browser.state.profiles[0].id).allSatisfy { $0.url.host() != "private-secret.example" })
        // 保存場所のどのファイルにも、プライベートのタブの ID もページも出てこない
        for file in files() {
            let data = (try? Data(contentsOf: file)) ?? Data()
            let text = String(decoding: data, as: UTF8.self)
            #expect(!text.contains("private-secret"), "\(file.lastPathComponent)")
            #expect(!text.contains(id.uuidString), "\(file.lastPathComponent)")
            #expect(!text.contains("プライベート"), "\(file.lastPathComponent)")
        }
        #expect(!files().contains { $0.lastPathComponent.contains(id.uuidString) })
        #expect(Set(files()).subtracting(before).allSatisfy { !$0.path.contains("/tabs/") || !$0.lastPathComponent.contains(id.uuidString) })
        let unused = FileManager.default.temporaryDirectory.appending(path: "VamosPrivate-unused")
        #expect(!FileManager.default.fileExists(atPath: unused.appending(path: "tabs/\(id.uuidString).state").path))
    }

    @Test func プライベートのウィンドウは次の起動で戻さない() throws {
        let window = manager.newPrivateWindow()
        let privateSession = try #require(manager.privateSession(of: window))
        privateSession.browser.openTab(url: URL(string: "about:blank#private")!, origin: .user, select: true)
        manager.isTerminating = true
        manager.recordFrames()
        session.saveEverything()
        let next = AppSession(directory: directory, dataStores: .memory, passwordService: service)
        #expect(next.browser.state.windows.count == 1)
        #expect(next.browser.state.spaces.allSatisfy { $0.name != "プライベート" })
    }

    @Test func プライベートは暗い見た目で_ほかのウィンドウの見た目を変えない() throws {
        let normal = manager.controllers[0]
        let window = manager.newPrivateWindow()
        let privateSession = try #require(manager.privateSession(of: window))
        let space = privateSession.browser.activeSpace
        #expect(space.theme?.mode == .dark)
        #expect(window.palette.isDark)
        #expect(window.window?.title == "プライベート")
        normal.render()
        #expect(normal.palette.solid != window.palette.solid)
    }

    /// ディスクの保存場所にあるファイル
    private func files() -> [URL] {
        let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey])
        return (enumerator?.allObjects as? [URL] ?? []).filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
    }
}
