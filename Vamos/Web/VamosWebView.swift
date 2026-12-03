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
        Self.live.add(self)
    }

    /// 生きているすべての WebView（弱く持つ）。ポインタが動くたびに窓の中のビューを全部たどらず、これだけを見る
    private static let live = NSHashTable<VamosWebView>.weakObjects()

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// ポインタの動きは、AppKit が位置だけで（上に何が重なっていても）ページの追跡の枠へ届ける。WebKit はこれを自分の
    /// 受け手（ビューの mouseMoved を通らない）で受けるので、上に別の画面（重ねて出したサイドバー、カード、ライブラリなど）が
    /// あるときもページのボタンやリンクが反応してしまう。そこで、ポインタが重なりの上にある間だけ、このビューの追跡の枠を外して
    /// しまっておき、ページには「離れた」を送る。重なりから出たら枠を戻す（公開の API だけ。うまくいかなければ前と同じに戻るだけ）
    private var parkedAreas: [NSTrackingArea] = []
    private(set) var isPointerCovered = false

    func setPointerCovered(_ covered: Bool, event: NSEvent) {
        guard covered != isPointerCovered else { return }
        isPointerCovered = covered
        if covered {
            parkTrackingAreas()
            if let window, let exit = NSEvent.enterExitEvent(with: .mouseExited, location: event.locationInWindow, modifierFlags: [],
                                                             timestamp: event.timestamp, windowNumber: window.windowNumber, context: nil,
                                                             eventNumber: 0, trackingNumber: 0, userData: nil) {
                mouseExited(with: exit)
            }
        } else {
            unparkTrackingAreas()
        }
    }

    /// 枠をしまっている間も、窓にポインタの動きが届き続けるようにする見張りの枠（何もしない受け手）。
    /// これがないと、重なりが消えたあと動きの知らせが来ず、ページの枠を戻せないことがある
    private var sentinel: NSTrackingArea?

    private func parkTrackingAreas() {
        let areas = trackingAreas.filter { $0 !== sentinel }
        parkedAreas += areas
        for area in areas { removeTrackingArea(area) }
        if sentinel == nil {
            let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInActiveApp, .inVisibleRect], owner: PointerSentinel.shared)
            addTrackingArea(area)
            sentinel = area
        }
    }

    private func unparkTrackingAreas() {
        if let sentinel { removeTrackingArea(sentinel) }
        sentinel = nil
        for area in parkedAreas where !trackingAreas.contains(area) { addTrackingArea(area) }
        parkedAreas = []
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // 覆われている間に WebKit が枠を作り直したら、それもしまう
        if isPointerCovered {
            parkedAreas.removeAll()
            parkTrackingAreas()
        }
    }

    override func mouseMoved(with event: NSEvent) {
        // 先頭の応答者として届いた分も、覆われている間はページへ渡さない
        guard !isPointerCovered else { return }
        super.mouseMoved(with: event)
    }

    /// 窓の中のポインタの位置で、各ページが覆われているかを決める（VamosWindow が動くたびに呼ぶ）
    static func updateCoverage(in window: NSWindow, event: NSEvent) {
        guard let content = window.contentView else { return }
        let webViews = live.allObjects.filter { $0.window === window && $0.isDescendant(of: content) }
        guard !webViews.isEmpty else { return }
        let point = content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
        let hit = content.hitTest(point)
        for webView in webViews {
            let inside = webView.bounds.contains(webView.convert(event.locationInWindow, from: nil))
            let onPage = hit.map { $0 === webView || $0.isDescendant(of: webView) } ?? false
            webView.setPointerCovered(inside && !onPage && !webView.isHiddenOrHasHiddenAncestor, event: event)
        }
    }

    /// 利用者が最後にこのページをクリック・キーで操作した時刻。打った入力を利用者のものとみなすか（UnsavedInput、9.4）と、
    /// ページの `window.print()` を利用者の操作によるものとみなすか（TabRuntime.pagePrintRequested）に使う
    private(set) var lastUserInput: Date?

    override func mouseDown(with event: NSEvent) {
        lastUserInput = Date()
        super.mouseDown(with: event)
    }

    override func otherMouseDown(with event: NSEvent) {
        lastUserInput = Date()
        super.otherMouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        lastUserInput = Date()
        super.keyDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        lastUserInput = Date()
        super.rightMouseDown(with: event)
    }

    /// 本物の操作として時刻を残す（テスト用）
    func noteUserInput() { lastUserInput = Date() }

    /// 本物の操作（クリック・キー）からこの秒数のうちのページの依頼を、利用者の操作によるものとみなす
    /// （確認なしのダウンロード・窓・外のアプリ・通知の許可。9.0、9.8、9.11）
    static let userActionWindow: TimeInterval = 5

    /// 1 回の操作で 1 度だけ許すもの
    enum UserActionUse: Hashable {
        case download
        case popup
        case formResubmission
    }

    /// 利用者（ツールバー・メニュー・スワイプ・タブの立て直し）が始めた戻る・進む・再読み込みの時刻。
    /// ページの `history.back()`・`location.reload()` はここを通らない。フォームの送り直しを尋ねるかの判定に使う（9.4）
    private var lastBrowserTraversal: Date?

    @discardableResult override func goBack() -> WKNavigation? {
        lastBrowserTraversal = Date()
        return super.goBack()
    }

    @discardableResult override func goForward() -> WKNavigation? {
        lastBrowserTraversal = Date()
        return super.goForward()
    }

    @discardableResult override func go(to item: WKBackForwardListItem) -> WKNavigation? {
        lastBrowserTraversal = Date()
        return super.go(to: item)
    }

    @discardableResult override func reload() -> WKNavigation? {
        lastBrowserTraversal = Date()
        return super.reload()
    }

    @discardableResult override func reloadFromOrigin() -> WKNavigation? {
        lastBrowserTraversal = Date()
        return super.reloadFromOrigin()
    }

    /// ブラウザが始めた戻る・進む・再読み込みを、`window` 秒のうちなら 1 度だけ使う
    func consumeBrowserTraversal(within window: TimeInterval, now: Date = Date()) -> Bool {
        guard let time = lastBrowserTraversal, now.timeIntervalSince(time) <= window else { return false }
        lastBrowserTraversal = nil
        return true
    }

    /// 用途ごとに、最後に使った操作の時刻（WebView と一緒に消える）
    private var usedUserActions: [UserActionUse: Date] = [:]
    /// このページが最後に窓を開いた時刻（TabRuntime の窓の判定。操作の見えない窓は、この 1 秒後まで開かせない）
    var lastPopup: Date?

    /// 本物の操作から `userActionWindow` 秒のうちなら、その操作の時刻
    func recentUserAction(now: Date = Date()) -> Date? {
        guard let input = lastUserInput, now.timeIntervalSince(input) <= Self.userActionWindow else { return nil }
        return input
    }

    /// 本物の操作を、その用途に 1 度だけ使う。`userActionWindow` 秒のうちの操作で、同じ用途にまだ使っていなければ true
    func consumeUserAction(_ use: UserActionUse, now: Date = Date()) -> Bool {
        guard let action = recentUserAction(now: now), usedUserActions[use] != action else { return false }
        usedUserActions[use] = action
        return true
    }

    /// 本物のキー・クリックからこの秒数のうちに来た入力だけを、利用者が打ち込んだものとする（UnsavedInput）
    static let userInputWindow: TimeInterval = 3

    /// 入力欄に打ち込んで、まだ送っていない（UnsavedInput が立てる）。自動アンロードで外さない（9.4）
    var hasUnsavedInput = false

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
        // 分割では右クリックした側が選んでいる側と限らないので、このページのタブを項目に持たせる
        let translate = NSMenuItem(title: String(localized: "日本語に翻訳"), action: #selector(MainWindowController.translatePage(_:)), keyEquivalent: "")
        translate.representedObject = tabID
        menu.addItem(translate)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // ⌘V など、keyDown を通らずにページへ届くキーも本物の操作として残す（UnsavedInput）
        if window?.firstResponder === self || (window?.firstResponder as? NSView)?.isDescendant(of: self) == true {
            lastUserInput = Date()
        }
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

    static func configuration(dataStore: WKWebsiteDataStore, passkeys: PasskeyService? = nil, passwords: PasswordService? = nil, notifications: NotificationService? = nil, linkHover: LinkHoverHandler? = nil, translator: PageTranslator? = nil) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.userContentController = userContentController(passkeys: passkeys, passwords: passwords, notifications: notifications, linkHover: linkHover, translator: translator)
        configuration.websiteDataStore = dataStore
        configuration.applicationNameForUserAgent = applicationNameForUserAgent
        configuration.preferences.isElementFullscreenEnabled = true
        // N-06：利用者の操作を伴わない窓は WebKit に止めさせる
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        return configuration
    }

    /// タブごとのスクリプトの置き場（差し込むスクリプトと、それぞれの世界の受け口）。ふだんのタブも、ページが開いた窓も、これで作る。
    /// 広告ブロックの規則と例外はこの置き場ごとに付け外しするので、タブどうしで共有しない（9.10）
    static func userContentController(passkeys: PasskeyService? = nil, passwords: PasswordService? = nil, notifications: NotificationService? = nil, linkHover: LinkHoverHandler? = nil, translator: PageTranslator? = nil) -> WKUserContentController {
        let controller = WKUserContentController()
        // パスキー（9.6）：ページの世界に差し替えのスクリプトと受け口を置く
        if let passkeys {
            controller.addScriptMessageHandler(passkeys, contentWorld: .page, name: PasskeyService.handlerName)
            controller.addUserScript(PasskeyScript.userScript)
        }
        // パスワード（9.7）：専用の隔離した世界に、すべての枠で入れる。受け口もその世界にだけ置く
        if let passwords {
            controller.addScriptMessageHandler(passwords, contentWorld: PasswordScript.world, name: PasswordScript.handlerName)
            controller.addUserScript(PasswordScript.userScript)
        }
        // 通知（9.8）：ページの世界で Notification を差し替え、受け口を置く
        if let notifications {
            controller.addScriptMessageHandler(notifications, contentWorld: .page, name: NotificationScript.handlerName)
            controller.addUserScript(NotificationScript.userScript)
        }
        // リンクの行き先（10.2）：隔離した世界にだけ受け口を置く
        if let linkHover {
            controller.add(linkHover, contentWorld: .defaultClient, name: LinkHover.handlerName)
            controller.addUserScript(LinkHover.userScript)
        }
        // 翻訳（9.14）：専用の隔離した世界に受け口だけ置く（スクリプトは選んだときに入れる）
        if let translator {
            controller.add(translator, contentWorld: TranslationScript.world, name: TranslationScript.handlerName)
        }
        // 送っていない入力（9.4）：専用の隔離した世界に、すべての枠で入れる。受け口もその世界にだけ置く
        controller.add(UnsavedInputHandler.shared, contentWorld: UnsavedInput.world, name: UnsavedInput.handlerName)
        controller.addUserScript(UnsavedInput.userScript)
        controller.addUserScript(scrollbarScript)
        controller.addUserScript(SwipeNavigator.userScript)
        controller.addUserScript(noGeolocationScript)
        return controller
    }

    // MARK: 位置情報（F-22）は持たない（9.9）

    /// 位置情報の権限を持たないアプリでは、WebKit はページの `getCurrentPosition` に成功も失敗も返さず、待たせたままにする
    /// （確認も出ない。非公開の委譲先を置いても呼ばれない【実測 2026-12-04】）。地図などのページが待ち続けないよう、
    /// ページの世界で `navigator.geolocation` の 3 つを差し替え、いつも権限のエラー（PERMISSION_DENIED、1）を返す
    static let noGeolocationSource = """
    (() => {
      const g = navigator.geolocation;
      if (!g) return;
      const P = window.GeolocationPositionError ? GeolocationPositionError.prototype : Object.prototype;
      const fail = (error) => {
        if (typeof error !== 'function') return;
        const e = Object.create(P, { code: { value: 1 }, message: { value: 'User denied Geolocation' } });
        setTimeout(() => { try { error(e); } catch (_) {} }, 0);
      };
      let next = 1;
      const define = (name, value) => { try { Object.defineProperty(g, name, { value, configurable: true, writable: true }); } catch (_) {} };
      define('getCurrentPosition', function getCurrentPosition(success, error) { fail(error); });
      define('watchPosition', function watchPosition(success, error) { fail(error); return next++; });
      define('clearWatch', function clearWatch() {});
    })();
    """

    private static var noGeolocationScript: WKUserScript {
        WKUserScript(source: noGeolocationSource, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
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

/// 見張りの枠の受け手。動きの知らせを受けるだけで、何もしない
@MainActor
private final class PointerSentinel: NSResponder {
    static let shared = PointerSentinel()
    override func mouseMoved(with event: NSEvent) {}
}
