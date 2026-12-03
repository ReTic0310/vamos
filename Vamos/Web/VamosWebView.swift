import AppKit
import WebKit

/// すべてのタブで使う WebView（6.5）。
/// メインメニューにあるキーを、ページより先にメニューへ渡す。
/// これにより、ページが ⌘W や ⌘T を奪うことも、フォーカスの位置で効かなくなることもない。
final class VamosWebView: WKWebView {
    let tabID: UUID

    init(tabID: UUID, configuration: WKWebViewConfiguration) {
        self.tabID = tabID
        super.init(frame: .zero, configuration: configuration)
        // 12 章。2 本指の横スワイプで戻る・進むのは自前で行う（WebKit の、ページの写しが横に滑る動きは使わない。SwipeNavigator）
        allowsBackForwardNavigationGestures = false
        // ピンチと 2 本指のダブルタップで拡大（Safari と同じ。pageZoom とは別の、見た目だけの拡大）
        allowsMagnification = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// ポインタの動きは位置だけで届くので、上に別の画面（重ねて出したサイドバー、確認、URL バーなど）があるときもページが反応する。
    /// 本当にこのページの上にあるときだけ渡す。重なりに入ったら、ページのホバーを解く
    private var pointerCovered = false

    private func isUnderPointer(_ event: NSEvent) -> Bool {
        guard let content = window?.contentView else { return true }
        let point = content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
        guard let hit = content.hitTest(point) else { return false }
        return hit === self || hit.isDescendant(of: self)
    }

    override func mouseMoved(with event: NSEvent) {
        if isUnderPointer(event) {
            pointerCovered = false
            super.mouseMoved(with: event)
        } else if !pointerCovered {
            pointerCovered = true
            super.mouseExited(with: event)
        }
    }

    /// 横スワイプで戻る・進む（TabView が持つ）
    weak var swipe: SwipeNavigator?

    override func scrollWheel(with event: NSEvent) {
        super.scrollWheel(with: event)
        swipe?.handle(event)
    }

    /// ページの右クリックの最後に「日本語に翻訳」を足す（9.14。項目の名前はメニューの確認で「原文に戻す」に変わる）
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        guard let scheme = url?.scheme?.lowercased(), ["http", "https", "file"].contains(scheme) else { return }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "日本語に翻訳", action: Selector(("translatePage:")), keyEquivalent: ""))
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let menu = NSApp.mainMenu, menu.performKeyEquivalent(with: event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// すべての WKWebView に共通の設定（12 章）
@MainActor
enum WebViewSettings {
    /// Safari と同じ UA にする。Safari 26 以降は版の番号が macOS と揃っている
    static var applicationNameForUserAgent: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "Version/\(v.majorVersion).\(v.minorVersion) Safari/605.1.15"
    }

    static func configuration(dataStore: WKWebsiteDataStore, passkeys: PasskeyService? = nil, notifications: NotificationService? = nil, linkHover: LinkHoverHandler? = nil, translator: PageTranslator? = nil) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        // パスキー（9.6）：ページの世界に差し替えのスクリプトと受け口を置く
        if let passkeys {
            configuration.userContentController.addScriptMessageHandler(passkeys, contentWorld: .page, name: PasskeyService.handlerName)
            configuration.userContentController.addUserScript(PasskeyScript.userScript)
        }
        // 通知（9.8）：ページの世界で Notification を差し替え、受け口を置く
        if let notifications {
            configuration.userContentController.addScriptMessageHandler(notifications, contentWorld: .page, name: NotificationScript.handlerName)
            configuration.userContentController.addUserScript(NotificationScript.userScript)
        }
        // リンクの行き先（10.2）：隔離した世界にだけ受け口を置く
        if let linkHover {
            configuration.userContentController.add(linkHover, contentWorld: .defaultClient, name: LinkHover.handlerName)
            configuration.userContentController.addUserScript(LinkHover.userScript)
        }
        // 翻訳（9.14）：専用の隔離した世界に受け口だけ置く（スクリプトは選んだときに入れる）
        if let translator {
            configuration.userContentController.add(translator, contentWorld: TranslationScript.world, name: TranslationScript.handlerName)
        }
        configuration.websiteDataStore = dataStore
        configuration.applicationNameForUserAgent = applicationNameForUserAgent
        configuration.preferences.isElementFullscreenEnabled = true
        // N-06：利用者の操作を伴わない窓は WebKit に止めさせる
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.userContentController.addUserScript(scrollbarScript)
        configuration.userContentController.addUserScript(SwipeNavigator.userScript)
        return configuration
    }

    // MARK: 細いスクロールバー（10.3）

    /// macOS が溝つきの太いスクロールバー（マウスをつないだときなど）を出す設定のあいだだけ、
    /// ページのスクロールバーを細い角丸のつまみに差し替える。重ねる型のときは macOS のものがすでに細いので触らない。
    /// サイトが自分で決めたスクロールバーは、そちらが優先される（指定の詳しさで負ける）
    static let scrollbarCSS = """
    ::-webkit-scrollbar{width:11px;height:11px;background:transparent}
    ::-webkit-scrollbar-track,::-webkit-scrollbar-corner{background:transparent}
    ::-webkit-scrollbar-thumb{background-color:rgba(128,128,128,.4);border-radius:8px;border:3px solid transparent;background-clip:content-box;min-height:40px;min-width:40px}
    ::-webkit-scrollbar-thumb:hover{background-color:rgba(128,128,128,.62);border-width:2px}
    ::-webkit-scrollbar-thumb:active{background-color:rgba(128,128,128,.78);border-width:2px}
    """

    static var usesThinScrollbars: Bool { NSScroller.preferredScrollerStyle == .legacy }

    private static var scrollbarScript: WKUserScript {
        let css = scrollbarCSS.replacingOccurrences(of: "\n", with: "")
        let source = """
        (() => {
          if (document.getElementById('__vamos_sb')) return;
          const s = document.createElement('style');
          s.id = '__vamos_sb';
          s.textContent = `\(css)`;
          s.disabled = \(usesThinScrollbars ? "false" : "true");
          (document.head || document.documentElement).appendChild(s);
        })();
        """
        return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false)
    }

    /// 設定が変わったら、開いているページにも当てる（新しく作る WebView は作るときの設定で入る）
    static func scrollbarToggleScript() -> String {
        "(() => { const s = document.getElementById('__vamos_sb'); if (s) s.disabled = \(usesThinScrollbars ? "false" : "true"); })();"
    }
}
