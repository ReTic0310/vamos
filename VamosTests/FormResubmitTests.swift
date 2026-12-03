import AppKit
import Foundation
import Testing
import WebKit
@testable import Vamos

/// POST の結果のタブ（9.4）。ローカルの脅威の洗い出しで見つけた問題の再現と、その直しの確かめ：
/// - WebKit の `interactionState` は POST の本文（パスワードを含む）を持ち、そのまま tabs/<ID>.state に書いていた
/// - その状態を戻す（アンロードしたタブを選び直す・再起動）と、WebKit は確認なしに同じ POST をもう一度送っていた
/// テストの宿主は待ち受けができない（サンドボックス）ので、本物の HTTP の代わりにテスト用のスキーム（WKURLSchemeHandler）で、
/// 本物の TabRuntime を通して確かめる。キーチェーンには触れない（パスワードのサービス名は既定のまま、保存の流れを通さない）
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)))
struct FormResubmitTests {
    static let password = "hunter2-secret"
    /// ID とパスワードの欄だけのログインの画面
    static let loginLikeHTML = "<form><input id=user type=email name=email><input id=pw type=password name=password></form>"

    /// 送られた要求を覚える、小さな銀行のサイト
    @MainActor final class FormServer: NSObject, WKURLSchemeHandler {
        var requests: [(method: String, path: String, body: String)] = []
        var posts: [(path: String, body: String)] { requests.filter { $0.method == "POST" }.map { ($0.path, $0.body) } }

        func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
            let request = task.request
            var body = request.httpBody.map { String(decoding: $0, as: UTF8.self) } ?? ""
            if body.isEmpty, let stream = request.httpBodyStream {
                stream.open()
                var buffer = [UInt8](repeating: 0, count: 4096)
                var data = Data()
                while stream.hasBytesAvailable {
                    let n = stream.read(&buffer, maxLength: buffer.count)
                    if n <= 0 { break }
                    data.append(buffer, count: n)
                }
                stream.close()
                body = String(decoding: data, as: UTF8.self)
            }
            let path = request.url?.path ?? ""
            requests.append((request.httpMethod ?? "GET", path, body))
            let html: String
            switch path {
            case "/login":
                html = "<title>Login</title><form id=f method=post action='/transfer'><input name=user value=alice>"
                    + "<input type=password name=pass id=pass><input name=amount value=5000></form>"
            case "/frame": html = "<title>Frame</title><iframe src='/login'></iframe>"
            case "/transfer": html = "<title>Sent</title><p>transfer done</p><a id=next href='/other'>next</a>"
            default: html = "<title>Other</title>"
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/html"])!
            task.didReceive(response)
            task.didReceive(Data(html.utf8))
            task.didFinish()
        }

        func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
    }

    /// TabRuntime と、テスト用のスキームの受け口
    @MainActor final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appending(path: "VamosFormResubmit-\(UUID().uuidString)")
        var browser = Browser(state: .initial())
        var runtime: TabRuntime
        var server = FormServer()
        /// 表示中のタブを載せる窓（確認のボタンは窓に載ってから押せる。画面には出さない）
        let window = offscreenWindow()

        init() {
            runtime = TabRuntime(browser: browser, directory: directory, dataStores: .memory)
            connect()
        }

        private func connect() {
            runtime.testSchemeHandlers = ["vamostest": server]
            browser.onEvent = { [unowned self] event in
                if case .discard(let ids, let remove) = event { runtime.discard(ids, removeSavedState: remove) }
            }
        }

        /// 終了して起動し直す：今の状態から Browser と TabRuntime を作り直す（同じ保存場所）。サーバーも新しくする
        func relaunch() {
            runtime.saveAllInteractionStates()
            runtime.discard(Array(runtime.loadedTabIDs), removeSavedState: false)
            browser = Browser(state: browser.state)
            runtime = TabRuntime(browser: browser, directory: directory, dataStores: .memory)
            server = FormServer()
            connect()
        }

        /// ログインの画面を開き、パスワードを入れて送る（POST）。結果の画面のタブ
        func submitLogin(select: Bool = true) async throws -> UUID {
            let tab = browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: select)
            let view = try #require(runtime.view(for: tab))
            if select {
                view.frame = window.contentView!.bounds
                window.contentView!.addSubview(view)
            }
            _ = await waitUntil { !view.webView.isLoading }
            view.webView.load(URLRequest(url: URL(string: "vamostest://bank/login")!))
            #expect(await waitUntil(timeout: .seconds(20)) { !view.webView.isLoading && view.webView.url?.path == "/login" })
            _ = try await runJS(view.webView, "document.getElementById('pass').value = '\(FormResubmitTests.password)'; document.getElementById('f').submit(); return true;")
            #expect(await waitUntil(timeout: .seconds(20)) { !view.webView.isLoading && view.webView.title == "Sent" })
            #expect(server.posts.contains { $0.path == "/transfer" && $0.body.contains(FormResubmitTests.password) })
            #expect(runtime.hasPostResult(tab))
            return tab
        }

        /// 保存場所の下で、パスワードを含むファイル
        func filesWithPassword() -> [String] {
            let needle = Data(FormResubmitTests.password.utf8)
            guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) else { return [] }
            return enumerator.compactMap { item in
                guard let url = item as? URL, let data = try? Data(contentsOf: url), data.range(of: needle) != nil else { return nil }
                return url.lastPathComponent
            }
        }

        func tearDown() {
            runtime.discard(Array(runtime.loadedTabIDs), removeSavedState: true)
            window.close()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// 自動アンロード（UnloadPolicy → discard(removeSavedState: false)）で外してから選び直す：
    /// 状態にパスワードを書かず、選び直したら今の URL を GET で開く（POST を送り直さない）
    @Test func アンロードしたPOSTの結果のタブを選び直してもフォームを送り直さない() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.submitLogin()
        f.runtime.discard([tab], removeSavedState: false)
        #expect(f.filesWithPassword().isEmpty, "tabs/<ID>.state に POST の本文（パスワード）が書かれた")

        f.server.requests = []
        let again = try #require(f.runtime.view(for: tab))
        #expect(await waitUntil(timeout: .seconds(20)) { !again.webView.isLoading && again.webView.title == "Sent" })
        try? await Task.sleep(for: .milliseconds(500))
        #expect(f.server.posts.isEmpty, "選び直しただけで POST \(f.server.posts.map(\.path)) を送り直した")
        #expect(f.server.requests.contains { $0.method == "GET" && $0.path == "/transfer" }, "今の URL を GET で開き直していない")
    }

    /// 終了・再起動（Web エンジンの更新の再起動・異常終了のあと）でタブを戻したとき
    @Test func 再起動でPOSTの結果のタブを戻してもフォームを送り直さない() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.submitLogin()
        f.relaunch()
        #expect(f.filesWithPassword().isEmpty, "終了で tabs/<ID>.state に POST の本文（パスワード）が書かれた")
        #expect(f.browser.state.tab(tab) != nil)
        let view = try #require(f.runtime.view(for: tab))
        #expect(await waitUntil(timeout: .seconds(20)) { !view.webView.isLoading && view.webView.title == "Sent" })
        try? await Task.sleep(for: .milliseconds(500))
        #expect(f.server.posts.isEmpty, "再起動で戻しただけで POST \(f.server.posts.map(\.path)) を送り直した")
        #expect(f.server.requests.contains { $0.method == "GET" && $0.path == "/transfer" })
    }

    /// POST の結果から先へ進んだタブも、戻る一覧に POST の項目（本文を含む）が残るので、状態を書かない。
    /// 戻して表示中のタブで「戻る」と、黙って送らずに尋ね、キャンセルなら送らない
    @Test func POSTの結果のタブを戻してもフォームを送り直さず_パスワードを書かない() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.submitLogin()
        let view = try #require(f.runtime.view(for: tab))
        // 結果の画面から、ふつうのリンクで先へ進む（POST の項目は戻る一覧に残る）
        _ = try await runJS(view.webView, "document.getElementById('next').click(); return true;")
        #expect(await waitUntil(timeout: .seconds(20)) { !view.webView.isLoading && view.webView.title == "Other" })
        #expect(view.webView.backForwardList.backList.count >= 2)
        // WebKit の状態そのものは本文を持つ（だから書かない）
        let raw = try #require(view.webView.interactionState as? Data)
        let webKitKeepsBody = raw.range(of: Data(Self.password.utf8)) != nil
        #expect(f.runtime.hasPostResult(tab))

        // 表示中のタブで戻る：POST の結果の項目へ戻るには送り直しが要る。尋ねる
        f.server.requests = []
        view.webView.goBack()
        #expect(await waitUntil(timeout: .seconds(10)) { view.prompts.contains { $0.spec.message == String(localized: "フォームをもう一度送信しますか？") } },
                "フォームの送り直しを尋ねなかった（WebKit の状態に本文 \(webKitKeepsBody ? "あり" : "なし")）")
        #expect(f.server.posts.isEmpty, "答える前に POST を送った")
        if let prompt = view.prompts.first { try await prompt.press(0) }
        try? await Task.sleep(for: .milliseconds(500))
        #expect(f.server.posts.isEmpty, "キャンセルしたのに POST を送った")

        // アンロード・再起動しても、戻る一覧の POST の本文をディスクに書かない
        f.runtime.discard([tab], removeSavedState: false)
        #expect(f.filesWithPassword().isEmpty, "戻る一覧の POST の本文（パスワード）が tabs/<ID>.state に書かれた")
        f.server.requests = []
        let again = try #require(f.runtime.view(for: tab))
        #expect(await waitUntil(timeout: .seconds(20)) { !again.webView.isLoading && again.webView.title?.isEmpty == false })
        try? await Task.sleep(for: .milliseconds(500))
        #expect(f.server.posts.isEmpty, "選び直しただけで POST を送り直した")
    }

    /// 表示中のタブで POST の結果を読み込み直す：尋ね、「再送信」なら送る。裏のタブでは尋ねずに止める
    @Test func POSTの結果の読み込み直しは表示中なら尋ね_裏のタブでは送らない() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        let tab = try await f.submitLogin()
        let view = try #require(f.runtime.view(for: tab))
        f.server.requests = []
        view.webView.reload()
        #expect(await waitUntil(timeout: .seconds(10)) { !view.prompts.isEmpty })
        let prompt = try #require(view.prompts.first)
        #expect(prompt.spec.buttons == [String(localized: "キャンセル"), String(localized: "再送信")])
        try await prompt.press(1)
        #expect(await waitUntil(timeout: .seconds(20)) { f.server.posts.contains { $0.path == "/transfer" } }, "「再送信」を選んだのに送らない")

        // 裏へ回してから読み込み直す（自動の読み込み直し・ページのスクリプト）：尋ねずに止める
        _ = await waitUntil { !view.webView.isLoading }
        let other = f.browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        _ = f.runtime.view(for: other)
        #expect(!f.browser.isDisplayed(tab))
        f.server.requests = []
        view.webView.reload()
        try? await Task.sleep(for: .seconds(1))
        #expect(view.prompts.isEmpty)
        #expect(f.server.posts.isEmpty, "裏のタブが POST を送り直した")
    }

    /// 前の版が書いた状態（POST の本文を含む tabs/<ID>.state）を戻すとき：WebKit が送り直す POST は止め、同じ URL を GET で開く
    @Test func 前の版が書いたPOSTを含む状態を戻してもフォームを送り直さない() async throws {
        let f = Fixture()
        defer { f.tearDown() }
        // 前の版と同じ：WebKit の interactionState をそのままファイルに書く
        let configuration = WebViewSettings.configuration(dataStore: .nonPersistent())
        configuration.setURLSchemeHandler(f.server, forURLScheme: "vamostest")
        let raw = VamosWebView(tabID: UUID(), configuration: configuration)
        raw.load(URLRequest(url: URL(string: "vamostest://bank/login")!))
        #expect(await waitUntil(timeout: .seconds(20)) { !raw.isLoading && raw.url?.path == "/login" })
        _ = try await runJS(raw, "document.getElementById('pass').value = '\(Self.password)'; document.getElementById('f').submit(); return true;")
        #expect(await waitUntil(timeout: .seconds(20)) { !raw.isLoading && raw.title == "Sent" })
        let legacy = try #require(raw.interactionState as? Data)
        let tab = f.browser.openTab(url: URL(string: "vamostest://bank/transfer")!, origin: .user, select: false)
        try FileManager.default.createDirectory(at: f.directory.appending(path: "tabs"), withIntermediateDirectories: true)
        try legacy.write(to: f.directory.appending(path: "tabs/\(tab.uuidString).state"))

        f.server.requests = []
        let view = try #require(f.runtime.view(for: tab))
        #expect(await waitUntil(timeout: .seconds(20)) { !view.webView.isLoading && view.webView.title == "Sent" })
        try? await Task.sleep(for: .milliseconds(500))
        #expect(f.server.posts.isEmpty, "前の版の状態を戻しただけで POST を送り直した")
        #expect(f.server.requests.contains { $0.method == "GET" && $0.path == "/transfer" })
        // 戻したら消す（パスワードを含む前の版の状態を残さない）
        #expect(f.filesWithPassword().isEmpty)
    }
}
