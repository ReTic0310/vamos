import Foundation
import Testing
import WebKit
@testable import Vamos

/// 7c59096 の独立レビューの再現。直したあとは退行のテストとして残す。
/// 裏のタブのダウンロードは、操作の直後の時間の窓・移動の種類で「利用者が始めたか」を推し量るのをやめ、確認なしに始めるのは
/// ブラウザが始めた一番上の枠の移動の応答だけにした（9.11）
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)))
struct IndependentReview7c59096Tests {

    /// 移動の依頼を記録して、すべて断る
    @MainActor final class Recorder: NSObject, WKNavigationDelegate {
        var actions: [(url: String, type: WKNavigationType, button: Int, main: Bool)] = []
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            let url = action.request.url?.absoluteString ?? ""
            if url.hasPrefix("https://app.example/go") {
                actions.append((url, action.navigationType, action.buttonNumber, action.targetFrame?.isMainFrame ?? true))
                return .cancel
            }
            return .allow
        }
    }

    /// M-b の前提：ページのスクリプトだけで（利用者の操作なしに）a.click()・form.submit() をすると、WebKit は
    /// .linkActivated・.formSubmitted として報告する。元はこれが来ないことを確かめていた（WebKit の振る舞いなので直せない）。
    /// 今は移動の種類を見ないので、WebKit が報告した種類のまま裏のタブの移動の判定に通し、操作の直後でも預かることを確かめる
    @Test func スクリプトのa_clickとform_submitの移動は種類によらず預かる() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: configuration)
        let recorder = Recorder()
        webView.navigationDelegate = recorder
        let waiter = LoadWaiter()
        webView.navigationDelegate = waiter
        webView.loadHTMLString("<html><body><p>x</p></body></html>", baseURL: URL(string: "https://app.example/page")!)
        try await waiter.wait()
        webView.navigationDelegate = recorder
        // setTimeout の中から（利用者の操作の文脈なし）
        _ = try await runJS(webView, """
            setTimeout(() => {
              const a = document.createElement('a'); a.href = 'https://app.example/go-link'; document.body.appendChild(a); a.click();
            }, 50);
            return true
            """)
        #expect(await waitUntil(timeout: .seconds(10)) { recorder.actions.count >= 1 })
        _ = try await runJS(webView, """
            setTimeout(() => {
              const f = document.createElement('form'); f.method = 'POST'; f.action = 'https://app.example/go-form'; document.body.appendChild(f); f.submit();
            }, 50);
            return true
            """)
        #expect(await waitUntil(timeout: .seconds(10)) { recorder.actions.count >= 2 })
        let link = try #require(recorder.actions.first { $0.url.hasSuffix("go-link") })
        let form = try #require(recorder.actions.first { $0.url.hasSuffix("go-form") })

        let browser = Browser(state: .initial())
        let shown = browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let background = browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: false)
        let directory = FileManager.default.temporaryDirectory.appending(path: "VamosIR-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = TabRuntime(browser: browser, directory: directory, dataStores: .memory, passwordService: TestKeychain.service("VamosTests IR "),
                                 downloadsDirectory: directory)
        _ = try #require(runtime.view(for: shown))
        let view = try #require(runtime.view(for: background))
        view.webView.loadHTMLString("<p>x</p>", baseURL: URL(string: "https://app.example/page")!)
        #expect(await waitUntil(timeout: .seconds(15)) { !view.webView.isLoading && view.webView.url?.host() == "app.example" })
        let frames = try await FrameCollector.collect(origin: "https://app.example/")
        for (n, type) in [link.type, form.type].enumerated() {
            // 利用者がこのタブを操作した直後（コマンドバーの印は先の移動で使い切る）
            runtime.noteUserActivation(background)
            let used = FakeNavigationAction(url: URL(string: "https://app.example/used\(n)")!, target: frames.main, source: frames.main, type: .other)
            #expect(await runtime.webView(view.webView, decidePolicyFor: used) == .allow)
            runtime.navigationStarted(background, key: ObjectIdentifier(NSObject()))
            let url = URL(string: "https://app.example/export\(n)")!
            let scripted = FakeNavigationAction(url: url, target: frames.main, source: frames.main, type: type)
            #expect(await runtime.webView(view.webView, decidePolicyFor: scripted) == .allow)
            runtime.navigationStarted(background, key: ObjectIdentifier(NSObject()))
            #expect(await runtime.downloadResponsePolicy(view.webView, url: url, isMainFrame: true) == .download)
            #expect(runtime.heldDownloadCount(background) == n + 1, "WebKit が \(type.rawValue) と報告した移動の応答を、確認なしに始めた")
        }
        runtime.discard([background, shown], removeSavedState: true)
    }

    /// M-b の抜け道：裏のタブで、利用者がページを操作してから 15 秒以内にページのスクリプトが a.click() で移る（WebKit は .linkActivated）。
    /// 元はその移動を 10 分まで信じ、5 分後に来た応答のダウンロードを確認なしに始めていた。今は移動の種類も操作の時刻も見ず、預かる
    @Test func スクリプトのa_clickの移動は操作の直後でも信じない() async throws {
        let browser = Browser(state: .initial())
        let shown = browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let background = browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: false)
        let directory = FileManager.default.temporaryDirectory.appending(path: "VamosIR-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = TabRuntime(browser: browser, directory: directory, dataStores: .memory, passwordService: TestKeychain.service("VamosTests IR "),
                                 downloadsDirectory: directory)
        _ = try #require(runtime.view(for: shown))
        let view = try #require(runtime.view(for: background))
        view.webView.loadHTMLString("<p>x</p>", baseURL: URL(string: "https://app.example/page")!)
        #expect(await waitUntil(timeout: .seconds(15)) { !view.webView.isLoading && view.webView.url?.host() == "app.example" })
        var clock = Date()
        runtime.now = { clock }
        let frames = try await FrameCollector.collect(origin: "https://app.example/")
        // 利用者がこのタブで操作した（ページの中のクリックと同じ。印は先の移動で使い切る）
        runtime.noteUserActivation(background)
        let used = FakeNavigationAction(url: URL(string: "https://app.example/used")!, target: frames.main, source: frames.main, type: .other)
        #expect(await runtime.webView(view.webView, decidePolicyFor: used) == .allow)
        runtime.navigationStarted(background, key: ObjectIdentifier(NSObject()))
        // 3 秒後、ページのスクリプトが a.click()（WebKit は .linkActivated で報告する。上のテスト）
        clock += 3
        let scripted = FakeNavigationAction(url: URL(string: "https://app.example/slow")!, target: frames.main, source: frames.main, type: .linkActivated)
        #expect(await runtime.webView(view.webView, decidePolicyFor: scripted) == .allow)
        runtime.navigationStarted(background, key: ObjectIdentifier(NSObject()))
        clock += 300
        #expect(await runtime.downloadResponsePolicy(view.webView, url: URL(string: "https://app.example/slow")!, isMainFrame: true) == .download)
        #expect(runtime.heldDownloadCount(background) == 1, "スクリプトの a.click() の移動の応答を、5 分後に裏のタブで確認なしに始めた")
        runtime.discard([background, shown], removeSavedState: true)
    }

    /// 枠の移動の記録は 64 件まで。広告の枠の入れ替わりが続いても、一番上と同じオリジンの枠の記録は別のオリジンの記録より後に消す。
    /// 同じオリジンの枠の応答は、裏のタブでは預かる（黙って断らない。L2）
    @Test func 別のオリジンの枠が記録を押し出しても同じオリジンの枠の応答は預かる() async throws {
        let browser = Browser(state: .initial())
        let shown = browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let background = browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: false)
        let directory = FileManager.default.temporaryDirectory.appending(path: "VamosIR-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = TabRuntime(browser: browser, directory: directory, dataStores: .memory, passwordService: TestKeychain.service("VamosTests IR "),
                                 downloadsDirectory: directory)
        _ = try #require(runtime.view(for: shown))
        let view = try #require(runtime.view(for: background))
        view.webView.loadHTMLString("<p>x</p>", baseURL: URL(string: "https://app.example/page")!)
        #expect(await waitUntil(timeout: .seconds(15)) { !view.webView.isLoading && view.webView.url?.host() == "app.example" })
        let own = try await FrameCollector.collect(origin: "https://app.example/")
        let ads = try await FrameCollector.collect(origin: "https://ads.example/")
        let export = URL(string: "https://app.example/export.csv")!
        #expect(await runtime.webView(view.webView, decidePolicyFor: FakeNavigationAction(url: export, target: own.sub, source: own.main, type: .other)) == .allow)
        for n in 0..<64 {
            let url = URL(string: "https://ads.example/slot?\(n)")!
            _ = await runtime.webView(view.webView, decidePolicyFor: FakeNavigationAction(url: url, target: ads.sub, source: ads.sub, type: .other))
        }
        let policy = await runtime.downloadResponsePolicy(view.webView, url: export, isMainFrame: false)
        #expect(policy == .download && runtime.heldDownloadCount(background) == 1,
                "同じオリジンの枠の書き出しを、記録が押し出されたので黙って断った（policy=\(policy.rawValue)）")
        runtime.discard([background, shown], removeSavedState: true)
    }

    /// 印の使い残し（L1）：コマンドバーで外のスキーム（mailto: など）を開くと、移動の判定は外のアプリの分かれで返る。
    /// 印は判定の最初に使い切るので、そのあとのページのスクリプトの移動（.other）には残らない
    @Test func 外のスキームの読み込みの印をページのスクリプトが使えない() async throws {
        let browser = Browser(state: .initial())
        let shown = browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let background = browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: false)
        let directory = FileManager.default.temporaryDirectory.appending(path: "VamosIR-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = TabRuntime(browser: browser, directory: directory, dataStores: .memory, passwordService: TestKeychain.service("VamosTests IR "),
                                 downloadsDirectory: directory)
        _ = try #require(runtime.view(for: shown))
        let view = try #require(runtime.view(for: background))
        view.webView.loadHTMLString("<p>x</p>", baseURL: URL(string: "https://app.example/page")!)
        #expect(await waitUntil(timeout: .seconds(15)) { !view.webView.isLoading && view.webView.url?.host() == "app.example" })
        var clock = Date()
        runtime.now = { clock }
        let frames = try await FrameCollector.collect(origin: "https://app.example/")
        // コマンドバーから mailto: を開いた（load と同じく印を付ける）
        runtime.noteUserActivation(background)
        let mail = FakeNavigationAction(url: URL(string: "mailto:a@b.example")!, target: frames.main, source: frames.main, type: .other)
        #expect(await runtime.webView(view.webView, decidePolicyFor: mail) == .cancel)
        clock += 2
        let scripted = FakeNavigationAction(url: URL(string: "https://app.example/slow")!, target: frames.main, source: frames.main, type: .other)
        #expect(await runtime.webView(view.webView, decidePolicyFor: scripted) == .allow)
        runtime.navigationStarted(background, key: ObjectIdentifier(NSObject()))
        clock += 300
        #expect(await runtime.downloadResponsePolicy(view.webView, url: URL(string: "https://app.example/slow")!, isMainFrame: true) == .download)
        #expect(runtime.heldDownloadCount(background) == 1, "ページのスクリプトの移動が残った印を使い、5 分後の応答を確認なしに始めた")
        runtime.discard([background, shown], removeSavedState: true)
    }

    /// L-b の抜け（M2）：空白を含むローカルのパス（macOS ではよくある）を検索エンジンへ送っていた。候補の取得も 1 文字ごとに送っていた
    @Test func 空白を含むローカルのパスは検索エンジンへ送らない() {
        for input in ["/Users/tao/Library/Application Support/Vamos/state.json", "~/Documents/確定申告 2025.pdf",
                      "/Users/tao/Desktop/Screenshot 2026-12-04 at 10.00.00.png", "file:/Users/tao/My File.pdf"] {
            let url = CommandInput.url(for: input, engine: .google)
            #expect(url == nil, "「\(input)」を \(url?.host() ?? "") へ送る")
            #expect(CommandBarModel.suggestURL(for: input, engine: .google) == nil, "「\(input)」の候補を取りに送る")
        }
    }

    /// 最初の語がローカルのパスの始まり（`/Users/`・`/Volumes/` など）なら、空白を含んでも断る。1 語で `/` で始まるものも断る。
    /// `file:` で始まる入力は、空白を含んでも、大文字でも断る
    @Test func ローカルのパスとfileの入力は送らない() {
        let refused = ["/Users/x/Library/Application Support/Vamos", "/Volumes/USB Drive/a.txt", "/private/var/folders/x y", "/System/Library/a b",
                       "/Library/Application Support/x", "/Applications/Google Chrome.app", "/tmp/a b.txt", "/var/log/system log",
                       "/opt/homebrew/a b", "~/Documents/確定申告 2025.pdf", "~ /Documents", "~/", "~", "/USERS/x/a b.pdf",
                       "/etc/hosts", "/r/apple", "/",
                       "file:/Users/x/My File.pdf", "  FILE:/Users/x/My File.pdf", "File:relative name", "file: too large", "file:"]
        for input in refused {
            #expect(CommandInput.isRefused(input), "\(input)")
            #expect(CommandInput.url(for: input, engine: .google) == nil, "「\(input)」を検索エンジンへ送る")
            #expect(CommandBarModel.suggestURL(for: input, engine: .duckDuckGo) == nil, "「\(input)」の候補を取りに送る")
        }
        for input in ["/r/apple subreddit", "/ etc", "/etc hosts とは", "~user", "c++/cli", "filesystem 比較", "files: list", "Users/x y"] {
            #expect(!CommandInput.isRefused(input), "\(input)")
            #expect(CommandInput.url(for: input, engine: .google)?.host() == "www.google.com", "「\(input)」を検索できない")
            #expect(CommandBarModel.suggestURL(for: input, engine: .google) != nil, "\(input)")
        }
    }

    /// ページが開いたタブ（⌘ クリック・ページが開いた窓）は、開いた元で操作して間もなくなければ、最初の移動もブラウザが始めたものにしない
    @Test func ページが開いたタブの最初の移動はブラウザが始めたものにしない() async throws {
        let browser = Browser(state: .initial())
        let shown = browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let opened = browser.openTab(url: URL(string: "about:blank")!, origin: .page(opener: shown), select: false)
        #expect(browser.isOpenedByPage(opened) && !browser.isOpenedByPage(shown))
        let directory = FileManager.default.temporaryDirectory.appending(path: "VamosIR-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = TabRuntime(browser: browser, directory: directory, dataStores: .memory, passwordService: TestKeychain.service("VamosTests IR "),
                                 downloadsDirectory: directory)
        _ = try #require(runtime.view(for: shown))
        let view = try #require(runtime.view(for: opened))
        let frames = try await FrameCollector.collect(origin: "https://app.example/")
        let url = URL(string: "https://app.example/export")!
        #expect(await runtime.webView(view.webView, decidePolicyFor: FakeNavigationAction(url: url, target: frames.main, source: frames.main, type: .other)) == .allow)
        runtime.navigationStarted(opened, key: ObjectIdentifier(NSObject()))
        #expect(await runtime.downloadResponsePolicy(view.webView, url: url, isMainFrame: true) == .download)
        #expect(runtime.heldDownloadCount(opened) == 1, "ページが開いたタブの最初の移動の応答を、確認なしに始めた")
        runtime.discard([opened, shown], removeSavedState: true)
    }

    /// 裏のタブで、オリジンが分かっていて一番上と違う枠からのダウンロードは今までどおり断る。オリジンが分からない枠は預かる
    @Test func 裏のタブの別のオリジンの枠は断り_分からない枠は預かる() async throws {
        let browser = Browser(state: .initial())
        let shown = browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let background = browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: false)
        let directory = FileManager.default.temporaryDirectory.appending(path: "VamosIR-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = TabRuntime(browser: browser, directory: directory, dataStores: .memory, passwordService: TestKeychain.service("VamosTests IR "),
                                 downloadsDirectory: directory)
        _ = try #require(runtime.view(for: shown))
        let view = try #require(runtime.view(for: background))
        view.webView.loadHTMLString("<p>x</p>", baseURL: URL(string: "https://app.example/page")!)
        #expect(await waitUntil(timeout: .seconds(15)) { !view.webView.isLoading && view.webView.url?.host() == "app.example" })
        runtime.noteUserActivation(background)
        #expect(await runtime.downloadDecision(background, webView: view.webView, isMainFrame: false, from: "https://ads.example") == .deny)
        #expect(await runtime.downloadDecision(background, webView: view.webView, isMainFrame: false, from: nil) == .hold)
        #expect(await runtime.downloadDecision(background, webView: view.webView, isMainFrame: false, from: "https://app.example") == .hold)
        runtime.discard([background, shown], removeSavedState: true)
    }
}
