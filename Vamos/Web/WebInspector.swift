import ObjectiveC
import WebKit

/// Web インスペクタ（設定の詳細で入れる。既定は切）。
/// 入れると `isInspectable`（公開 API）を立て、右クリックの「要素の詳細を表示」から開ける。
/// メニューの ⌥⌘I で直接開くのだけは、公開 API がないので Safari と同じ非公開の `_inspector`・`show` を使う。
/// 名前と型を照合し、合わなければ ⌥⌘I の項目が灰色になるだけにする（右クリックからは開ける。ほかの動作には影響しない）
@MainActor
enum WebInspector {
    private static let inspectorSelector = NSSelectorFromString("_inspector")
    private static let showSelector = NSSelectorFromString("show")

    static let canShowDirectly: Bool = {
        guard let getter = class_getInstanceMethod(WKWebView.self, inspectorSelector),
              let getterType = method_getTypeEncoding(getter), String(cString: getterType).hasPrefix("@"),
              let inspectorClass = NSClassFromString("_WKInspector"),
              let show = class_getInstanceMethod(inspectorClass, showSelector),
              let showType = method_getTypeEncoding(show), String(cString: showType).hasPrefix("v") else { return false }
        return method_getNumberOfArguments(show) == 2
    }()

    private typealias ObjectGetter = @convention(c) (AnyObject, Selector) -> AnyObject?
    private typealias Action = @convention(c) (AnyObject, Selector) -> Void

    /// 開けたら true
    @discardableResult
    static func show(_ webView: WKWebView) -> Bool {
        guard canShowDirectly, webView.isInspectable else { return false }
        let inspector = unsafeBitCast(webView.method(for: inspectorSelector), to: ObjectGetter.self)(webView, inspectorSelector)
        guard let inspector, inspector.responds(to: showSelector) else { return false }
        unsafeBitCast(inspector.method(for: showSelector), to: Action.self)(inspector, showSelector)
        return true
    }
}
