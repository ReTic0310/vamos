import AppKit
import Security
import Synchronization
import Testing
import UserNotifications
import WebKit
@testable import Vamos

/// テスト用のキーチェーンのサービス名（使い捨て）。作った名前を覚えておき、テストのプロセスが終わるときに、
/// その名前と `<名前> Keys` の項目をすべて消す（テストごとに片付けを書き忘れても、項目が利用者のキーチェーンに溜まらない）。
/// 利用者の本物の名前は KeychainWipeGuard が断る
enum TestKeychain {
    private static let names = Mutex<Set<String>>([])
    private static let registered = Mutex(false)

    /// `prefix` に UUID を付けた名前
    static func service(_ prefix: String) -> String {
        register(prefix + UUID().uuidString)
    }

    /// 決まった名前を、終わるときに消すものとして覚える
    @discardableResult
    static func register(_ name: String) -> String {
        names.withLock { _ = $0.insert(name) }
        let first = registered.withLock { done in
            defer { done = true }
            return !done
        }
        if first {
            // 終わるときの片付けは、xcodebuild がテストの宿主を終わらせ方によって走らないことがある。始めるときに前の回の残りも消す
            sweepLeftovers()
            atexit { TestKeychain.removeAll() }
        }
        return name
    }

    /// テストが作る項目の名前（接頭辞＋UUID、鍵なら末尾に「 Keys」）。本物の名前（Vamos Passwords など）には合わない
    nonisolated(unsafe) static let leftoverPattern = #/^(Vamos Passwords (Test|RedTeam|Routing) |Vamos Passkeys Test |VamosTests( [A-Za-z0-9]+)+ |VamosTests-|VamosFinalReview-|VamosReviewTests-)[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}( Keys)?$/#

    /// 前の回のテストが残した項目を消す。名前は `leftoverPattern` に合うものだけ、本物の名前は KeychainWipeGuard が断る
    static func sweepLeftovers() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let items = result as? [[String: Any]] else { return }
        // 1 時間より前に作った項目のある名前だけ（同じ時に別の xcodebuild のテストが動いていても、その項目は消さない）
        let cutoff = Date().addingTimeInterval(-3600)
        let services = Set(items.compactMap { item -> String? in
            guard let created = item[kSecAttrCreationDate as String] as? Date, created < cutoff else { return nil }
            return item[kSecAttrService as String] as? String
        })
        for service in services where service.wholeMatch(of: leftoverPattern) != nil {
            // この回のテストが使っている名前（並んで動くテストが今作ったもの）は消さない。消す直前に確かめる
            let base = service.hasSuffix(" Keys") ? String(service.dropLast(" Keys".count)) : service
            guard !names.withLock({ $0.contains(base) || $0.contains(service) }) else { continue }
            KeychainWipeGuard.deleteAll(service: service)
        }
    }

    /// 覚えた名前の項目をすべて消す
    static func removeAll() {
        for name in names.withLock({ $0 }) { PasswordStore.removeAllKeychainItems(service: name) }
    }
}

/// 待ち合わせの道具。決まった時間を眠って待たず、条件か知らせを、期限つきで待つ

/// 条件が成り立つまで待つ。期限を過ぎたら偽。成り立てばすぐ返るので、期限は重い試験と並んでメインが詰まっても足りる長さにする
@MainActor
func waitUntil(timeout: Duration = .seconds(30), _ condition: () async throws -> Bool) async rethrows -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if try await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return try await condition()
}

/// 一番上の枠の読み込みが終わるまで待つ。失敗・プロセスの終了・期限切れは投げる
@MainActor
final class LoadWaiter: NSObject, WKNavigationDelegate {
    enum Failure: Error { case timeout, terminated }
    private var result: Result<Void, Error>?
    private var continuation: CheckedContinuation<Void, Error>?

    func wait(timeout: Duration = .seconds(15)) async throws {
        if let result { return try result.get() }
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: timeout)
                self?.finish(.failure(Failure.timeout))
            }
        }
    }

    private func finish(_ value: Result<Void, Error>) {
        guard result == nil else { return }
        result = value
        continuation?.resume(with: value)
        continuation = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(.success(())) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(.failure(error)) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish(.failure(error)) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finish(.failure(Failure.terminated)) }
}

/// 期限つきの JS。ページの Promise が終わらなくても、WebContent のプロセスが止まっていても、テストが止まらない
@MainActor
func runJS(_ webView: WKWebView, _ body: String, timeoutMS: Int = 5000, in frame: WKFrameInfo? = nil) async throws -> Any? {
    struct Timeout: Error {}
    struct Box: @unchecked Sendable { let value: Any? }
    let script = """
        return await Promise.race([
          (async () => { \(body) })(),
          new Promise((_, reject) => setTimeout(() => reject(new Error('timeout')), \(timeoutMS))),
        ]);
        """
    var done = false
    let box: Box = try await withCheckedThrowingContinuation { continuation in
        webView.callAsyncJavaScript(script, arguments: [:], in: frame, in: .page) { result in
            guard !done else { return }
            done = true
            switch result {
            case .success(let value): continuation.resume(returning: Box(value: value))
            case .failure(let error): continuation.resume(throwing: error)
            }
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(timeoutMS + 3000))
            guard !done else { return }
            done = true
            continuation.resume(throwing: Timeout())
        }
    }
    return box.value
}

extension Browser {
    /// 今のウィンドウから見た Browser（画面の部品に渡す）
    var windowView: WindowBrowser {
        WindowBrowser(model: self, windowID: focusedWindowID ?? state.windows[0].id)
    }
}

// MARK: - 確認の画面

/// 画面に出さない窓（ビューを窓に入れたときの動きを試す）
@MainActor
func offscreenWindow() -> NSWindow {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.borderless], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    return window
}

extension TabView {
    /// 出ている確認の画面
    var prompts: [PromptView] { subviews.compactMap { $0 as? PromptView } }
}

extension PromptView {
    /// 利用者がボタンを押す（押せるようになるまで待つ）
    func press(_ index: Int) async throws {
        func find(_ view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.tag == index, button.action != nil { return button }
            return view.subviews.lazy.compactMap(find).first
        }
        let button = try #require(find(self))
        #expect(await waitUntil { button.isEnabled })
        button.sendAction(button.action, to: button.target)
    }
}

// MARK: - 通知センターの偽物

/// 利用者の通知センターに触れない。出した通知を数える
@MainActor
final class FakeNotificationCenter: NotificationPosting {
    var authorized = true
    private(set) var authorizeCalls = 0
    private(set) var posted: [UNNotificationRequest] = []
    private(set) var removed: [String] = []

    func authorize() async -> Bool {
        authorizeCalls += 1
        return authorized
    }
    func post(_ request: UNNotificationRequest) async throws { posted.append(request) }
    func remove(_ identifiers: [String]) { removed += identifiers }
}

// MARK: - 本物の枠の情報

/// 本物の WKWebView から、一番上の枠と iframe の WKFrameInfo を取る（WKFrameInfo は自分では作れないため）
@MainActor
final class FrameCollector: NSObject, WKScriptMessageHandler {
    private(set) var frames: [WKFrameInfo] = []
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        frames.append(message.frameInfo)
    }

    /// `origin` のページと、その中の iframe の枠の情報
    static func collect(origin: String) async throws -> (main: WKFrameInfo, sub: WKFrameInfo, webView: WKWebView) {
        let collector = FrameCollector()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(collector, name: "frame")
        configuration.userContentController.addUserScript(WKUserScript(
            source: "window.webkit.messageHandlers.frame.postMessage(1)", injectionTime: .atDocumentEnd, forMainFrameOnly: false))
        let webView = WKWebView(frame: .zero, configuration: configuration)
        let waiter = LoadWaiter()
        webView.navigationDelegate = waiter
        webView.loadHTMLString("<iframe srcdoc='<p>sub</p>'></iframe>", baseURL: URL(string: origin))
        try await waiter.wait()
        #expect(await waitUntil { collector.frames.count >= 2 })
        let main = try #require(collector.frames.first { $0.isMainFrame })
        let sub = try #require(collector.frames.first { !$0.isMainFrame })
        return (main, sub, webView)
    }
}

/// 決めた内容の移動の依頼（WebKit の委譲を直接呼ぶため）
final class FakeNavigationAction: WKNavigationAction {
    private let _request: URLRequest
    private let _target: WKFrameInfo?
    private let _source: WKFrameInfo
    private let _type: WKNavigationType

    init(url: URL, target: WKFrameInfo?, source: WKFrameInfo, type: WKNavigationType = .linkActivated) {
        _request = URLRequest(url: url)
        _target = target
        _source = source
        _type = type
        super.init()
    }

    override var request: URLRequest { _request }
    override var targetFrame: WKFrameInfo? { _target }
    override var sourceFrame: WKFrameInfo { _source }
    override var navigationType: WKNavigationType { _type }
    override var shouldPerformDownload: Bool { false }
    override var modifierFlags: NSEvent.ModifierFlags { [] }
    override var buttonNumber: Int { 0 }
}
