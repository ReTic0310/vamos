import Foundation
import Testing
import WebKit
@testable import Vamos

/// WebKit は委譲のメソッドを Objective-C のセレクタで探す（実装していなければ既定の動作になり、エラーにはならない）。
/// Swift の名前を少し違えるとコンパイルは通るのに呼ばれなくなるので、頼っているセレクタをここで確かめる。
/// （カメラ・マイクの委譲を `requestMediaCapturePermissionFor` と書いていて、WebKit 既定の確認が出ていた）
struct WebKitDelegateTests {
    private func missing(_ type: NSObject.Type, _ selectors: [String]) -> [String] {
        selectors.filter { !type.instancesRespond(to: NSSelectorFromString($0)) }
    }

    @Test func ナビゲーションの委譲() {
        #expect(missing(TabRuntime.self, [
            "webView:decidePolicyForNavigationAction:decisionHandler:",
            "webView:decidePolicyForNavigationResponse:decisionHandler:",
            "webView:navigationAction:didBecomeDownload:",
            "webView:navigationResponse:didBecomeDownload:",
            "webView:didStartProvisionalNavigation:",
            "webView:didCommitNavigation:",
            "webView:didFinishNavigation:",
            "webView:didFailProvisionalNavigation:withError:",
            "webView:didFailNavigation:withError:",
            "webViewWebContentProcessDidTerminate:",
            "webView:didReceiveAuthenticationChallenge:completionHandler:",
        ]).isEmpty)
    }

    @Test func 画面の委譲() {
        #expect(missing(TabRuntime.self, [
            "webView:createWebViewWithConfiguration:forNavigationAction:windowFeatures:",
            "webViewDidClose:",
            "webView:runJavaScriptAlertPanelWithMessage:initiatedByFrame:completionHandler:",
            "webView:runJavaScriptConfirmPanelWithMessage:initiatedByFrame:completionHandler:",
            "webView:runJavaScriptTextInputPanelWithPrompt:defaultText:initiatedByFrame:completionHandler:",
            "webView:runOpenPanelWithParameters:initiatedByFrame:completionHandler:",
            "webView:requestMediaCapturePermissionForOrigin:initiatedByFrame:type:decisionHandler:",
            // 非公開の受け口（WKUIDelegatePrivate）：ページの window.print()
            "_webView:printFrame:pdfFirstPageSize:completionHandler:",
            "_webView:printFrame:",
        ]).isEmpty)
    }

    /// 右クリックのダウンロードは WKNavigationDelegatePrivate の受け口。TabRuntime が移動の委譲先であることも確かめる
    @Test func 右クリックのダウンロードは移動の委譲先に置く() {
        #expect(missing(TabRuntime.self, ["_webView:contextMenuDidCreateDownload:"]).isEmpty)
        let navigation = NSProtocolFromString("WKNavigationDelegatePrivate")
        #expect(navigation != nil)
        if let navigation {
            #expect(protocol_getMethodDescription(navigation, NSSelectorFromString("_webView:contextMenuDidCreateDownload:"), false, true).name != nil)
        }
    }

    @Test func ダウンロードとスクリプトの受け口() {
        #expect(missing(DownloadManager.self, [
            "download:decideDestinationUsingResponse:suggestedFilename:completionHandler:",
            "downloadDidFinish:",
            "download:didFailWithError:resumeData:",
        ]).isEmpty)
        #expect(missing(LinkHoverHandler.self, ["userContentController:didReceiveScriptMessage:"]).isEmpty)
        #expect(missing(PageTranslator.self, ["userContentController:didReceiveScriptMessage:"]).isEmpty)
        #expect(missing(UnsavedInputHandler.self, ["userContentController:didReceiveScriptMessage:"]).isEmpty)
        #expect(missing(PasskeyService.self, ["userContentController:didReceiveScriptMessage:replyHandler:"]).isEmpty)
        #expect(missing(NotificationService.self, [
            "userContentController:didReceiveScriptMessage:replyHandler:",
            "userNotificationCenter:willPresentNotification:withCompletionHandler:",
            "userNotificationCenter:didReceiveNotificationResponse:withCompletionHandler:",
        ]).isEmpty)
    }
}
