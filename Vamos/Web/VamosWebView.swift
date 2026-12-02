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
        // 12 章
        isInspectable = true
        allowsBackForwardNavigationGestures = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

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

    static func configuration(dataStore: WKWebsiteDataStore) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configuration.applicationNameForUserAgent = applicationNameForUserAgent
        configuration.preferences.isElementFullscreenEnabled = true
        // N-06：利用者の操作を伴わない窓は WebKit に止めさせる
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        return configuration
    }
}
