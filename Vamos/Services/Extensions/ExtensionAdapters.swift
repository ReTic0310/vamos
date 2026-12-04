import AppKit
import WebKit

/// Vamos のタブを拡張機能に見せる薄い殻（拡張機能の設計書 8 章）。ID ごとに 1 つを使い回す（WebKit はものの同一性で比べる）。
/// 許す操作は 8.3 の表のとおり。ここで作らないもの（ピン留め・複製・拡大率など）は WebKit が「できない」と返す
@MainActor
final class ExtensionTab: NSObject, WKWebExtensionTab {
    let id: UUID
    private weak var service: ExtensionService?

    init(id: UUID, service: ExtensionService) {
        self.id = id
        self.service = service
    }

    /// その文脈のプロファイルのタブのときだけ、サービスを渡す（ほかのプロファイルのタブは見せない・触らせない）
    private func service(_ context: WKWebExtensionContext) -> ExtensionService? {
        guard let service, service.belongs(id, to: context) else { return nil }
        return service
    }

    private var unsupported: NSError {
        NSError(domain: WKWebExtensionContext.errorDomain, code: 1, userInfo: [NSLocalizedDescriptionKey: "Not supported in Vamos"])
    }

    func window(for context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        service(context)?.window(containing: id)
    }

    func indexInWindow(for context: WKWebExtensionContext) -> Int {
        service(context)?.window(containing: id).flatMap { $0.tabIDs.firstIndex(of: id) } ?? NSNotFound
    }

    func webView(for context: WKWebExtensionContext) -> WKWebView? {
        // そのコントローラ（プロファイル）の Web 表示だけを渡す
        guard let webView = service(context)?.webView(of: id), webView.configuration.webExtensionController === context.webExtensionController else { return nil }
        return webView
    }

    func title(for context: WKWebExtensionContext) -> String? {
        service(context)?.browserState.tab(id).map { $0.customTitle ?? $0.title }
    }

    func isPinned(for context: WKWebExtensionContext) -> Bool {
        if case .pinned = service(context)?.browserState.place(of: id) { return true }
        return false
    }

    func isSelected(for context: WKWebExtensionContext) -> Bool {
        service(context)?.isSelected(id) ?? false
    }

    func url(for context: WKWebExtensionContext) -> URL? {
        service(context)?.webView(of: id)?.url ?? service(context)?.browserState.tab(id)?.url
    }

    func isLoadingComplete(for context: WKWebExtensionContext) -> Bool {
        !(service(context)?.webView(of: id)?.isLoading ?? false)
    }

    func isPlayingAudio(for context: WKWebExtensionContext) -> Bool {
        service(context)?.audioState(of: id) == .playing
    }

    func isMuted(for context: WKWebExtensionContext) -> Bool {
        service(context)?.audioState(of: id) == .muted
    }

    func setMuted(_ muted: Bool, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        service(context)?.setMuted(muted, tab: id)
        completionHandler(nil)
    }

    func zoomFactor(for context: WKWebExtensionContext) -> Double {
        Double(service(context)?.webView(of: id)?.pageZoom ?? 1)
    }

    func size(for context: WKWebExtensionContext) -> CGSize {
        service(context)?.webView(of: id)?.bounds.size ?? .zero
    }

    /// http・https だけ。ブラウザが始めた移動の印は付けない（拡張機能の移動は、ページの移動と同じく守る。8.3）
    func loadURL(_ url: URL, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        guard URLSchemePolicy.kind(of: url) == .web, let service = service(context), service.loadFromExtension(url, in: id) else {
            completionHandler(unsupported)
            return
        }
        completionHandler(nil)
    }

    func reload(fromOrigin: Bool, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        guard let webView = service(context)?.webView(of: id) else { return completionHandler(unsupported) }
        if fromOrigin { webView.reloadFromOrigin() } else { webView.reload() }
        completionHandler(nil)
    }

    func goBack(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        guard let webView = service(context)?.webView(of: id), webView.canGoBack else { return completionHandler(unsupported) }
        webView.goBack()
        completionHandler(nil)
    }

    func goForward(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        guard let webView = service(context)?.webView(of: id), webView.canGoForward else { return completionHandler(unsupported) }
        webView.goForward()
        completionHandler(nil)
    }

    func activate(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        service(context)?.activate(id)
        completionHandler(nil)
    }

    func close(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        service(context)?.close(id)
        completionHandler(nil)
    }

    /// 「押したときだけ」（6.3）：ボタンを押したタブには、そのページの間だけ許す
    func shouldGrantPermissionsOnUserGesture(for context: WKWebExtensionContext) -> Bool { true }
}

/// Vamos のふだんのウインドウを拡張機能に見せる薄い殻（8.1）。タブは表示中の Space のピン留めとタブ（サイドバーの並び）
@MainActor
final class ExtensionWindow: NSObject, WKWebExtensionWindow {
    let id: UUID
    private weak var service: ExtensionService?

    init(id: UUID, service: ExtensionService) {
        self.id = id
        self.service = service
    }

    var tabIDs: [UUID] { service?.tabIDs(inWindow: id) ?? [] }

    func tabs(for context: WKWebExtensionContext) -> [any WKWebExtensionTab] {
        guard let service else { return [] }
        return service.tabIDs(inWindow: id, for: context).map(service.tab)
    }

    func activeTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? {
        guard let service, let selected = service.selectedTab(inWindow: id), service.belongs(selected, to: context) else { return nil }
        return service.tab(selected)
    }

    func windowType(for context: WKWebExtensionContext) -> WKWebExtension.WindowType { .normal }

    func windowState(for context: WKWebExtensionContext) -> WKWebExtension.WindowState {
        guard let window = service?.nsWindow(id) else { return .normal }
        if window.isMiniaturized { return .minimized }
        if window.styleMask.contains(.fullScreen) { return .fullscreen }
        return .normal
    }

    func isPrivate(for context: WKWebExtensionContext) -> Bool { false }

    func frame(for context: WKWebExtensionContext) -> CGRect {
        service?.nsWindow(id)?.frame ?? .null
    }

    func screenFrame(for context: WKWebExtensionContext) -> CGRect {
        service?.nsWindow(id)?.screen?.frame ?? NSScreen.main?.frame ?? .null
    }

    func focus(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        service?.nsWindow(id)?.makeKeyAndOrderFront(nil)
        completionHandler(nil)
    }
}

/// 拡張機能のページ（オプションなど）のウインドウの移動の決まり：その拡張機能自身のページだけをこの窓で開き、
/// http・https はふつうのタブで開く。それ以外は開かない（8.4）
@MainActor
final class ExtensionPageNavigation: NSObject, WKNavigationDelegate {
    private weak var context: WKWebExtensionContext?
    private let openInTab: (URL) -> Void

    init(context: WKWebExtensionContext, openInTab: @escaping (URL) -> Void) {
        self.context = context
        self.openInTab = openInTab
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else { return decisionHandler(.cancel) }
        let isMain = navigationAction.targetFrame?.isMainFrame ?? true
        if url.scheme?.lowercased() == "webkit-extension" {
            // 自分のページだけ
            let own = context.map { $0.webExtensionController?.extensionContext(for: url) === $0 } ?? false
            return decisionHandler(own ? .allow : .cancel)
        }
        if !isMain, ["about", "blob", "data"].contains(url.scheme?.lowercased() ?? "") || URLSchemePolicy.kind(of: url) == .web {
            // 枠の中の Web のページ（埋め込み）は通す
            return decisionHandler(.allow)
        }
        if isMain, URLSchemePolicy.kind(of: url) == .web, navigationAction.navigationType == .linkActivated || navigationAction.targetFrame == nil {
            openInTab(url)
        }
        decisionHandler(.cancel)
    }
}
