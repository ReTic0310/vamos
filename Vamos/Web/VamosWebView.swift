import AppKit
import WebKit

/// すべてのタブで使う WebView（6.5）。
/// メインメニューにあるキーを、ページより先にメニューへ渡す。
/// これにより、ページが ⌘W や ⌘T を奪うことも、フォーカスの位置で効かなくなることもない。
final class VamosWebView: WKWebView {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let menu = NSApp.mainMenu, menu.performKeyEquivalent(with: event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
