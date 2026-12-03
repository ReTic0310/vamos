import Foundation

/// コマンドバーの入力の解釈（9.3「入力の解釈」）
enum CommandInput {
    /// 空白を含まず、スキームがあるか、ドットを含むか、`localhost` で始まるものは URL。それ以外は検索。
    /// `javascript:` など読み込まないスキーム（URLSchemePolicy）は URL とせず、検索する
    static func url(for raw: String, engine: SearchEngine) -> URL? {
        let input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return nil }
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
