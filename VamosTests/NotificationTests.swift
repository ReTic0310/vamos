import Testing
import WebKit
@testable import Vamos

/// 通知（F-14、9.8）
@MainActor
struct NotificationTests {
    @Test func ページに返す許可の値() {
        #expect(NotificationService.pageValue(.allow) == "granted")
        #expect(NotificationService.pageValue(.deny) == "denied")
        #expect(NotificationService.pageValue(.ask) == "default")
    }

    /// 同じ tag は置き換え、tag がなければ毎回別
    @Test func 通知の識別子() {
        let tab = UUID()
        let a = NotificationService.identifier(tabID: tab, origin: "https://a.com", tag: "chat", pageID: "n1")
        let b = NotificationService.identifier(tabID: tab, origin: "https://a.com", tag: "chat", pageID: "n2")
        #expect(a == b)
        #expect(NotificationService.identifier(tabID: tab, origin: "https://a.com", tag: "", pageID: "n1")
                != NotificationService.identifier(tabID: tab, origin: "https://a.com", tag: "", pageID: "n2"))
    }

    @Test func JSの文字列に埋める() {
        #expect(NotificationService.jsString("n1-2") == "\"n1-2\"")
        #expect(NotificationService.jsString("a\"); alert(1); (\"") == #""a\"); alert(1); (\"""#)
    }

    /// ページ側の差し替えを本物の WKWebView で動かす（アプリの代わりの受け口が、許可・表示に答える）
    @Test func ページの差し替え() async throws {
        final class Stub: NSObject, WKScriptMessageHandlerWithReply {
            var shown: [String] = []
            var ids: [String] = []
            var closed = 0
            func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                       replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
                let body = message.body as? [String: Any] ?? [:]
                switch body["type"] as? String {
                case "state": replyHandler("default", nil)
                case "request": replyHandler("granted", nil)
                case "show":
                    shown.append(body["title"] as? String ?? "")
                    ids.append(body["id"] as? String ?? "")
                    replyHandler(true, nil)
                case "close":
                    closed += 1
                    replyHandler(true, nil)
                default: replyHandler(nil, nil)
                }
            }
        }
        let stub = Stub()
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.addScriptMessageHandler(stub, contentWorld: .page, name: NotificationScript.handlerName)
        configuration.userContentController.addUserScript(NotificationScript.userScript)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        let delegate = LoadWaiter()
        webView.navigationDelegate = delegate
        webView.loadHTMLString("<p>x</p>", baseURL: URL(string: "https://example.com/"))
        await delegate.wait()

        let first = try await webView.callAsyncJavaScript("""
            window.__events = [];
            const before = Notification.permission;
            const answer = await Notification.requestPermission();
            window.__n = new Notification('こんにちは', { body: '本文', tag: 't' });
            __n.onshow = () => __events.push('show');
            __n.addEventListener('click', () => __events.push('click'));
            await new Promise(r => setTimeout(r, 100));
            return [before, answer, Notification.permission].join('|');
            """, contentWorld: .page) as? String
        #expect(first == "default|granted|granted")
        #expect(stub.shown == ["こんにちは"])
        // 利用者が通知を押した（アプリと同じ呼び出し）
        let id = try #require(stub.ids.first)
        _ = try await webView.callAsyncJavaScript("window.__vamosNotificationClicked(\(NotificationService.jsString(id)))", contentWorld: .page)
        let second = try await webView.callAsyncJavaScript("""
            __n.close();
            const permission = await navigator.permissions.query({ name: 'notifications' });
            return [__events.join(','), permission.state].join('|');
            """, contentWorld: .page) as? String
        #expect(second == "show,click|granted")
        #expect(stub.closed == 1)
    }
}

@MainActor
private final class LoadWaiter: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var finished = false
    func wait() async {
        if finished { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finished = true
        continuation?.resume()
        continuation = nil
    }
}
