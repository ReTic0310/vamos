import Foundation

/// タブに読み込んでよい URL のスキーム（9.0「URL のスキーム」）。取り込み・状態の復元・コマンドバー・`TabRuntime.load` で同じ判定を使う。
///
/// `WKWebView.load` に渡した `javascript:` は、移動の判定（decidePolicyFor）を通らず、今表示しているページのオリジンで動く。
/// そのため API から読み込むものは、ここで許したスキームだけにする
enum URLSchemePolicy {
    enum Kind: Equatable {
        /// http・https
        case web
        /// Vamos が自分で開く空のページ（about:blank・about:srcdoc）
        case internalPage
        /// ほかのアプリに渡すもの（mailto・tel・zoommtg など）。WebKit は表示せず、decidePolicyFor で確かめてから渡す
        case external
        /// 読み込まない（javascript・vbscript、表示中のページの権限で動くもの、ローカルのファイル、ほかの内部のページ）
        case blocked
    }

    /// 読み込まないスキーム。`file` と `data` は、一番上の枠では decidePolicyFor がもともと断る（Vamos 自身も読み込まない）
    static let blockedSchemes: Set<String> = [
        "javascript", "vbscript", "livescript", "data", "file", "blob", "filesystem", "about",
        "applewebdata", "x-apple-ql-id", "x-apple-ql-magic", "webkit-fake-url", "view-source",
    ]

    static let internalPages: Set<String> = ["blank", "srcdoc"]

    static func kind(of url: URL) -> Kind {
        guard let scheme = url.scheme?.lowercased(), !scheme.isEmpty else { return .blocked }
        switch scheme {
        case "http", "https":
            return url.host()?.isEmpty == false ? .web : .blocked
        case "about":
            // about:blank、about:blank#x、about:srcdoc だけ（WebKit は about:blank#x を about:blank%23x として返すことがある）
            let specifier = String(url.absoluteString.dropFirst("about:".count))
            let page = (specifier.removingPercentEncoding ?? specifier).prefix { $0 != "?" && $0 != "#" }.lowercased()
            return internalPages.contains(page) ? .internalPage : .blocked
        default:
            if blockedSchemes.contains(scheme) || scheme.hasPrefix("webkit-") || scheme.hasPrefix("x-apple-") { return .blocked }
            return .external
        }
    }

    /// 取り込んだもの・保存した状態から開いてよいか（http・https・空のページだけ）
    static func isRestorable(_ url: URL) -> Bool {
        switch kind(of: url) {
        case .web, .internalPage: true
        case .external, .blocked: false
        }
    }

    /// 利用者が開いたもの（コマンドバー・`TabRuntime.load`）として読み込んでよいか。ほかのアプリへの受け渡しは decidePolicyFor が確かめる
    static func isLoadable(_ url: URL) -> Bool {
        kind(of: url) != .blocked
    }

    /// 開けない URL の代わり
    static let blank = URL(string: "about:blank")!
}
