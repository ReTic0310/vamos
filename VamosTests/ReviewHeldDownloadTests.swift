import Foundation
import Testing
import WebKit
@testable import Vamos

/// cb61c4d のレビューで見つかった、裏のタブで預かるダウンロードの抜け道（9.11）の再現。直したあとは退行のテストとして残す。
/// レビューでは外の HTTP サーバーを使っていたが、テストの親のアプリはサンドボックスの中で待ち受けられない（network.server を持たない）ため、
/// ページは loadHTMLString、ファイルは blob: で作り、移動の判定と応答の判定は委譲を直接呼ぶ（RegressionReviewTests と同じ）
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)))
struct ReviewHeldDownloadTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "VamosHeldReview-\(UUID().uuidString)", directoryHint: .isDirectory)

    struct Setup {
        let browser: Browser
        let runtime: TabRuntime
        let shown: UUID
        let background: UUID
        let shownView: TabView
        let view: TabView
        let window: NSWindow
        let downloads: URL
    }

    private func setUp() async throws -> Setup {
        let browser = Browser(state: .initial())
        let shown = browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let background = browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: false)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let downloads = directory.appending(path: "Downloads", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let runtime = TabRuntime(browser: browser, directory: directory, dataStores: .memory, passwordService: TestKeychain.service("VamosTests HeldReview "),
                                 downloadsDirectory: downloads)
        let shownView = try #require(runtime.view(for: shown))
        let view = try #require(runtime.view(for: background))
        let window = offscreenWindow()
        window.contentView = shownView
        view.webView.loadHTMLString("<html><body><p>page</p></body></html>", baseURL: URL(string: "https://app.example/page")!)
        #expect(await waitUntil(timeout: .seconds(15)) { !view.webView.isLoading && view.webView.url?.host() == "app.example" })
        #expect(!browser.isDisplayed(background))
        return Setup(browser: browser, runtime: runtime, shown: shown, background: background, shownView: shownView, view: view, window: window,
                     downloads: downloads)
    }

    private func saved(_ s: Setup) -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: s.downloads.path)) ?? [] }

    /// ページのスクリプトで a.download を押す（blob:）
    private func clickDownload(_ s: Setup, _ name: String, in frame: WKFrameInfo? = nil) async throws {
        _ = try await runJS(s.view.webView, """
            const a = document.createElement('a');
            a.href = URL.createObjectURL(new Blob(['MZ-payload'], { type: 'application/octet-stream' }));
            a.download = '\(name)';
            document.body.appendChild(a);
            a.click();
            return true
            """, in: frame)
    }

    // MARK: - 預かると決めた直後にページを移る

    /// 預かると決めた（pendingHolds に積んだ）あと、didBecome の前に一番上の枠が確定しても、確認なしに保存しない
    @Test func 預かると決めた直後にページを移っても_確認なしに保存しない() async throws {
        let s = try await setUp()
        defer { s.window.close(); try? FileManager.default.removeItem(at: directory) }
        _ = try await runJS(s.view.webView, """
            const a = document.createElement('a');
            a.href = URL.createObjectURL(new Blob(['MZ-evil'], { type: 'application/octet-stream' }));
            a.download = 'race.bin';
            document.body.appendChild(a);
            a.click();
            location.href = 'about:blank';
            return true
            """)
        _ = await waitUntil(timeout: .seconds(10)) { !s.runtime.downloads.items.isEmpty }
        try? await Task.sleep(for: .seconds(2))
        #expect(s.runtime.downloads.items.isEmpty, "確認なしにダウンロードを始めた: \(s.runtime.downloads.items.map(\.filename))")
        #expect(saved(s).isEmpty, "確認なしに保存した: \(saved(s))")
    }

    /// 応答の経路でも同じ：一番上の枠の移動の応答（表示できない種類）を .download で受けたあと、ページがすぐ about:blank へ移る
    @Test func 応答のダウンロードを預かった直後にページを移っても_確認なしに保存しない() async throws {
        let s = try await setUp()
        defer { s.window.close(); try? FileManager.default.removeItem(at: directory) }
        _ = try await runJS(s.view.webView, """
            location.href = URL.createObjectURL(new Blob(['MZ-evil'], { type: 'application/octet-stream' }));
            setTimeout(() => { location.href = 'about:blank' }, 30);
            return true
            """)
        _ = await waitUntil(timeout: .seconds(10)) { !s.runtime.downloads.items.isEmpty || s.view.prompts.count > 0 }
        try? await Task.sleep(for: .seconds(2))
        #expect(s.runtime.downloads.items.isEmpty, "確認なしにダウンロードを始めた")
        #expect(saved(s).isEmpty)
    }

    // MARK: - 長く預けてから許可する

    /// 長く預けたあとで許可しても、保存できる（WebKit が保存先の決定を待つ）
    @Test func 九十秒預けてから許可しても保存できる() async throws {
        let s = try await setUp()
        defer { s.window.close(); try? FileManager.default.removeItem(at: directory) }
        try await clickDownload(s, "late.bin")
        #expect(await waitUntil(timeout: .seconds(15)) { s.view.prompts.count == 1 })
        try? await Task.sleep(for: .seconds(90))
        let heldBefore = s.runtime.heldDownloadCount(s.background)
        s.window.contentView = s.view
        try await s.view.prompts.first?.press(1)
        let finished = await waitUntil(timeout: .seconds(20)) { s.runtime.downloads.items.first?.status == .finished }
        #expect(finished, "90 秒待ったあとの許可で保存できない: \(String(describing: s.runtime.downloads.items.first?.status))、押す前の預かり \(heldBefore)、押したあとの確認 \(s.view.prompts.count)、一覧 \(s.runtime.downloads.items.count)")
        #expect(saved(s) == ["late.bin"])
    }

    // MARK: - 利用者が始めた移動（M-b）

    /// 利用者がコマンドバーから開いたページを読み終えたあと、15 秒以内にページのスクリプトが始めた移動は、利用者が始めた移動にしない。
    /// サーバーが応答を引き延ばすと（15 秒を過ぎると）、その応答のダウンロードは預かる。
    /// （元のテストは外のサーバーのリダイレクトで応答を引き延ばしていた。WKNavigationResponse は作れないので、応答の判定は直接呼ぶ）
    @Test func ページのスクリプトの移動は_操作の直後でも利用者の移動にしない() async throws {
        let s = try await setUp()
        defer { s.window.close(); try? FileManager.default.removeItem(at: directory) }
        var clock = Date()
        s.runtime.now = { clock }
        let frames = try await FrameCollector.collect(origin: "https://app.example/")
        let webView = s.view.webView
        // 利用者がコマンドバーから開いた（load と同じく操作を記録）→ その移動が始まり、確定した
        s.runtime.noteUserActivation(s.background)
        let typed = FakeNavigationAction(url: URL(string: "https://app.example/report")!, target: frames.main, source: frames.main, type: .other)
        #expect(await s.runtime.webView(webView, decidePolicyFor: typed) == .allow)
        let first = NSObject()
        s.runtime.navigationStarted(s.background, key: ObjectIdentifier(first))
        s.runtime.navigationEnded(s.background, key: ObjectIdentifier(first))
        // 1 秒後、ページのスクリプトが自分で移る（`location.href =`）。サーバーは応答を 20 秒引き延ばす
        clock += 1
        let scripted = FakeNavigationAction(url: URL(string: "https://app.example/slow")!, target: frames.main, source: frames.main, type: .other)
        #expect(await s.runtime.webView(webView, decidePolicyFor: scripted) == .allow)
        let second = NSObject()
        s.runtime.navigationStarted(s.background, key: ObjectIdentifier(second))
        clock += 20
        let policy = await s.runtime.downloadResponsePolicy(webView, url: URL(string: "https://app.example/slow")!, isMainFrame: true)
        #expect(policy == .download)
        #expect(s.runtime.heldDownloadCount(s.background) == 1, "ページが始めた移動の応答を、利用者の移動として確認なしに始めた")
        s.runtime.discard([s.background], removeSavedState: true)
    }

    /// 操作して間もないときのリンクのクリック・フォームの送信も、裏のタブでは預かる。元は「利用者が始めた移動として始める」を
    /// 確かめていたが、WebKit はページのスクリプトの a.click()・form.submit() も .linkActivated・.formSubmitted で報告する
    /// （7c59096 のレビュー）ため、移動の種類では見分けない。クリックしてから別のタブへ移った場合は、戻ったときに確認が出る
    @Test func 操作の直後のリンクとフォームも裏のタブでは預かる() async throws {
        let s = try await setUp()
        defer { s.window.close(); try? FileManager.default.removeItem(at: directory) }
        var clock = Date()
        s.runtime.now = { clock }
        let frames = try await FrameCollector.collect(origin: "https://app.example/")
        let webView = s.view.webView
        for (n, type) in [WKNavigationType.linkActivated, .formSubmitted, .other].enumerated() {
            // ページの中のクリック・キーと同じく、操作して間もない（コマンドバーの印は先の移動で使い切る）
            s.runtime.noteUserActivation(s.background)
            let used = FakeNavigationAction(url: URL(string: "https://app.example/used\(n)")!, target: frames.main, source: frames.main, type: .other)
            #expect(await s.runtime.webView(webView, decidePolicyFor: used) == .allow)
            s.runtime.navigationStarted(s.background, key: ObjectIdentifier(NSObject()))
            let action = FakeNavigationAction(url: URL(string: "https://app.example/export\(n)")!, target: frames.main, source: frames.main, type: type)
            #expect(await s.runtime.webView(webView, decidePolicyFor: action) == .allow)
            let navigation = NSObject()
            s.runtime.navigationStarted(s.background, key: ObjectIdentifier(navigation))
            clock += 60
            #expect(await s.runtime.downloadResponsePolicy(webView, url: URL(string: "https://app.example/export\(n)")!, isMainFrame: true) == .download)
            #expect(s.runtime.heldDownloadCount(s.background) == n + 1, "\(type.rawValue)：ページが始めた移動の応答を、確認なしに始めた")
            s.runtime.navigationEnded(s.background, key: ObjectIdentifier(navigation))
        }
        s.runtime.discard([s.background], removeSavedState: true)
    }

    /// 利用者が始めた移動でも、始めてから 10 分を過ぎて来た応答のダウンロードは預かる（サーバーが何時間も引き延ばしても、黙って保存しない）
    @Test func 利用者が始めた移動を信じるのは10分まで() async throws {
        let s = try await setUp()
        defer { s.window.close(); try? FileManager.default.removeItem(at: directory) }
        var clock = Date()
        s.runtime.now = { clock }
        let frames = try await FrameCollector.collect(origin: "https://app.example/")
        let webView = s.view.webView
        func start(_ path: String) async -> NSObject {
            s.runtime.noteUserActivation(s.background)
            let action = FakeNavigationAction(url: URL(string: "https://app.example/\(path)")!, target: frames.main, source: frames.main, type: .other)
            #expect(await s.runtime.webView(webView, decidePolicyFor: action) == .allow)
            let navigation = NSObject()
            s.runtime.navigationStarted(s.background, key: ObjectIdentifier(navigation))
            return navigation
        }
        // 9 分 59 秒なら始める
        let early = await start("early")
        clock += TabRuntime.browserNavigationTrust - 1
        #expect(await s.runtime.downloadResponsePolicy(webView, url: URL(string: "https://app.example/early")!, isMainFrame: true) == .download)
        #expect(s.runtime.heldDownloadCount(s.background) == 0)
        s.runtime.navigationEnded(s.background, key: ObjectIdentifier(early))
        // 1 時間後に来た応答は預かる
        _ = await start("late")
        clock += 3600
        #expect(await s.runtime.downloadResponsePolicy(webView, url: URL(string: "https://app.example/late")!, isMainFrame: true) == .download)
        #expect(s.runtime.heldDownloadCount(s.background) == 1, "1 時間後に来た応答のダウンロードを、確認なしに始めた")
        s.runtime.discard([s.background], removeSavedState: true)
    }

    // MARK: - 裏のタブの枠のダウンロード（M-a）

    /// 裏のタブのページが、同じオリジンの iframe（srcdoc）から a.download を押す：確認なしには始めず、預かって確認を出す。許可すれば保存する
    @Test func 裏のタブの同じオリジンのiframeのa_downloadは預かる() async throws {
        let s = try await setUp()
        defer { s.window.close(); try? FileManager.default.removeItem(at: directory) }
        let collector = FrameCollector()
        s.view.webView.configuration.userContentController.add(collector, name: "reviewFrame")
        defer { s.view.webView.configuration.userContentController.removeScriptMessageHandler(forName: "reviewFrame") }
        _ = try await runJS(s.view.webView, """
            const f = document.createElement('iframe');
            f.srcdoc = '<p>frame</p><script>window.webkit.messageHandlers.reviewFrame.postMessage(1)<\\/script>';
            document.body.appendChild(f);
            return true
            """)
        #expect(await waitUntil(timeout: .seconds(10)) { collector.frames.contains { !$0.isMainFrame } })
        let frame = try #require(collector.frames.first { !$0.isMainFrame })
        try await clickDownload(s, "frame.bin", in: frame)
        #expect(await waitUntil(timeout: .seconds(15)) { s.view.prompts.count == 1 }, "裏のタブの同じオリジンの枠のダウンロードを、預からなかった")
        #expect(s.runtime.downloads.items.isEmpty, "裏のタブの同じオリジンの iframe のダウンロードを、確認なしに始めた")
        #expect(s.runtime.heldDownloadCount(s.background) == 1)
        s.window.contentView = s.view
        try await s.view.prompts.first?.press(1)
        #expect(await waitUntil(timeout: .seconds(20)) { s.runtime.downloads.items.first?.status == .finished })
        #expect(saved(s) == ["frame.bin"])
    }

    /// 応答の経路：裏のタブの同じオリジンの iframe が、表示できない種類のファイルを読む。確認なしには始めず、預かる
    @Test func 裏のタブの同じオリジンのiframeの応答は預かる() async throws {
        let s = try await setUp()
        defer { s.window.close(); try? FileManager.default.removeItem(at: directory) }
        _ = try await runJS(s.view.webView, """
            const f = document.createElement('iframe');
            f.src = URL.createObjectURL(new Blob(['MZ-payload'], { type: 'application/octet-stream' }));
            document.body.appendChild(f);
            return true
            """)
        _ = await waitUntil(timeout: .seconds(10)) { !s.runtime.downloads.items.isEmpty || s.view.prompts.count > 0 }
        #expect(s.runtime.downloads.items.isEmpty, "裏のタブの同じオリジンの iframe のダウンロードを、確認なしに始めた")
        #expect(s.view.prompts.count == 1, "預からずに捨てた")
        #expect(s.runtime.heldDownloadCount(s.background) == 1)
        s.runtime.discard([s.background], removeSavedState: true)
    }

    /// 応答の経路では、応答の URL ではなく、移動を始めた枠のオリジンで比べる。別のオリジンの枠が一番上と同じオリジンの URL へ移っても、
    /// 裏のタブでは断る（表示中のタブなら、別のオリジンの枠として聞く）。同じオリジンの枠とオリジンが分からない枠は預かる。
    /// 元は「覚えていない枠は断る」「同じオリジンの枠は操作して間もなければ始める」を確かめていたが、7c59096 のレビュー（L2）と
    /// 時間の窓をやめたことに合わせて直した
    @Test func 枠の応答は応答のURLではなく枠のオリジンで比べる() async throws {
        let s = try await setUp()
        defer { s.window.close(); try? FileManager.default.removeItem(at: directory) }
        let webView = s.view.webView
        let ads = try await FrameCollector.collect(origin: "https://ads.example/")
        let own = try await FrameCollector.collect(origin: "https://app.example/")
        let file = URL(string: "https://app.example/export.csv")!
        // 別のオリジン（ads.example）の枠が、自分を app.example のファイルへ移す
        let fromAds = FakeNavigationAction(url: file, target: ads.sub, source: ads.sub, type: .other)
        #expect(await s.runtime.webView(webView, decidePolicyFor: fromAds) == .allow)
        #expect(await s.runtime.downloadResponsePolicy(webView, url: file, isMainFrame: false) == .cancel,
                "別のオリジンの枠の応答を、応答の URL が一番上と同じオリジンなので許した")
        #expect(s.runtime.heldDownloadCount(s.background) == 0)
        // 一番上の枠が、別のオリジンの枠（ads.example）を移す：移る枠のオリジンが違うので、同じオリジンにしない
        let intoAds = URL(string: "https://app.example/into-ads.csv")!
        #expect(await s.runtime.webView(webView, decidePolicyFor: FakeNavigationAction(url: intoAds, target: ads.sub, source: own.main, type: .other)) == .allow)
        #expect(await s.runtime.downloadResponsePolicy(webView, url: intoAds, isMainFrame: false) == .cancel)
        // 覚えていない枠の応答は、オリジンが分からないので預かる（L2。黙って捨てない）
        #expect(await s.runtime.downloadResponsePolicy(webView, url: URL(string: "https://app.example/unknown.csv")!, isMainFrame: false) == .download)
        #expect(s.runtime.heldDownloadCount(s.background) == 1)
        // 同じオリジンの枠は預かる。操作して間もなくても同じ
        let ownFile = URL(string: "https://app.example/own.csv#part")!
        #expect(await s.runtime.webView(webView, decidePolicyFor: FakeNavigationAction(url: ownFile, target: own.sub, source: own.sub, type: .other)) == .allow)
        #expect(await s.runtime.downloadResponsePolicy(webView, url: URL(string: "https://app.example/own.csv")!, isMainFrame: false) == .download)
        #expect(s.runtime.heldDownloadCount(s.background) == 2)
        s.runtime.noteUserActivation(s.background)
        #expect(await s.runtime.downloadDecision(s.background, webView: webView, isMainFrame: false, from: "https://app.example") == .hold)
        s.runtime.discard([s.background], removeSavedState: true)
    }

    /// 表示中のタブの枠は変わらない：同じオリジンは始め、別のオリジンは聞く
    @Test func 表示中のタブの枠は変わらない() async throws {
        let s = try await setUp()
        defer { s.window.close(); try? FileManager.default.removeItem(at: directory) }
        s.window.contentView = s.view
        s.browser.selectTab(s.background)
        #expect(s.browser.isDisplayed(s.background))
        let webView = s.view.webView
        #expect(await s.runtime.downloadDecision(s.background, webView: webView, isMainFrame: false, from: "https://app.example") == .allow)
        let ask = Task { await s.runtime.downloadDecision(s.background, webView: webView, isMainFrame: false, from: "https://ads.example") }
        #expect(await waitUntil(timeout: .seconds(5)) { s.view.prompts.count == 1 }, "別のオリジンの枠のダウンロードを聞かなかった")
        try await s.view.prompts.first?.press(0)
        #expect(await ask.value == .deny)
        #expect(s.runtime.heldDownloadCount(s.background) == 0)
    }

    // MARK: - 預かったダウンロードとアンロード（L-c）

    /// 預かったダウンロード（保存先を決めていない）は、裏のタブのアンロードを止めない。アンロードすると捨て、確認も消える
    @Test func 預かったダウンロードはアンロードを止めない() async throws {
        let s = try await setUp()
        defer { s.window.close(); try? FileManager.default.removeItem(at: directory) }
        try await clickDownload(s, "held.bin")
        #expect(await waitUntil(timeout: .seconds(15)) { s.view.prompts.count == 1 })
        #expect(s.runtime.heldDownloadCount(s.background) == 1)
        // 裏へ回ってから 1 時間たった
        s.runtime.now = { Date() + 3600 }
        let protected = await s.runtime.protectedTabs(critical: false)
        #expect(!protected.contains(s.background), "預かったダウンロードがあるだけで、裏のタブをアンロードしない")
        #expect(protected.contains(s.shown))
        s.runtime.unload([s.background])
        #expect(!s.runtime.loadedTabIDs.contains(s.background))
        #expect(s.runtime.heldDownloadCount(s.background) == 0)
        try? await Task.sleep(for: .seconds(1))
        #expect(s.runtime.downloads.items.isEmpty)
        #expect(saved(s).isEmpty)
    }
}
