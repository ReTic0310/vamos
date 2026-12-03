import Foundation

/// コマンドバーの入力の解釈（9.3「入力の解釈」）
enum CommandInput {
    /// 空白を含まず、スキームがあるか、ドットを含むか、`localhost` で始まるものは URL。それ以外は検索。
    /// `javascript:`・`file:` など読み込まないスキーム（URLSchemePolicy）で始まるものは、開かず検索もしない（nil）。
    /// 検索にすると、ローカルのパスや書きかけのスクリプトが検索エンジンへ送られる
    static func url(for raw: String, engine: SearchEngine) -> URL? {
        let input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, !hasBlockedScheme(input) else { return nil }
        if !input.contains(where: \.isWhitespace) {
            let lower = input.lowercased()
            if lower.range(of: #"^[a-z][a-z0-9+.\-]*://"#, options: .regularExpression) != nil
                || lower.hasPrefix("about:") || lower.hasPrefix("mailto:") {
                if let url = URL(string: input), URLSchemePolicy.isLoadable(url) { return url }
            } else if lower.hasPrefix("localhost") {
                if let url = URL(string: "http://" + input) { return url }
            } else if input.contains(".") {
                if let url = URL(string: "https://" + input), url.host() != nil { return url }
            }
        }
        return engine.searchURL(for: input)
    }

    /// 読み込まないスキーム（`file:`・`javascript:`・`data:`・`about:config` など）で始まる入力か。空白を含んでも見る
    /// （`file:///Users/a/My File.pdf`）。`about:blank`・`mailto:`・`localhost:3000` などは当たらない
    static func hasBlockedScheme(_ raw: String) -> Bool {
        let input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colon = input.firstIndex(of: ":") else { return false }
        let scheme = input[..<colon].lowercased()
        guard scheme.range(of: #"^[a-z][a-z0-9+.\-]*$"#, options: .regularExpression) != nil else { return false }
        if scheme == "about" {
            // about:blank・about:srcdoc は開く。それ以外の about: は読み込まない
            let page = input[input.index(after: colon)...].prefix { $0 != "?" && $0 != "#" }.lowercased()
            return !URLSchemePolicy.internalPages.contains(page)
        }
        return URLSchemePolicy.blockedSchemes.contains(scheme) || scheme.hasPrefix("webkit-") || scheme.hasPrefix("x-apple-")
    }
}

extension SearchEngine {
    /// 付録 A
    var name: String {
        switch self {
        case .google: "Google"
        case .duckDuckGo: "DuckDuckGo"
        case .bing: "Bing"
        case .perplexity: "Perplexity"
        case .kagi: "Kagi"
        case .claude: "Claude"
        }
    }

    var searchTemplate: String {
        switch self {
        case .google: "https://www.google.com/search?q=%s"
        case .duckDuckGo: "https://duckduckgo.com/?q=%s"
        case .bing: "https://www.bing.com/search?q=%s"
        case .perplexity: "https://www.perplexity.ai/search?q=%s"
        case .kagi: "https://kagi.com/search?q=%s"
        case .claude: "https://claude.ai/new?q=%s"
        }
    }

    func searchURL(for query: String) -> URL? {
        URL(string: searchTemplate.replacingOccurrences(of: "%s", with: CommandInput.encode(query)))
    }
}

extension CommandInput {
    /// 検索語を URL のクエリに入れられる形にする（`&`・`+`・`=`・`#`・`?` なども符号化する）
    static func encode(_ text: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=#?/")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }
}
