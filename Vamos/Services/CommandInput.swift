import Foundation

/// コマンドバーの入力の解釈（9.3「入力の解釈」）
enum CommandInput {
    /// 空白を含まず、スキームがあるか、ドットを含むか、`localhost` で始まるものは URL。それ以外は検索。
    /// 開かず検索もしない（nil）もの（`isRefused`）：`javascript:` など読み込まないスキーム（URLSchemePolicy）の 1 語の入力、
    /// `file:` で始まる入力、スキームのないローカルのパス（`/Users/…`・`~/…`。空白を含んでも）。検索にすると、ローカルのパスや書きかけのスクリプトが検索エンジンへ送られる
    static func url(for raw: String, engine: SearchEngine) -> URL? {
        let input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, !isRefused(input) else { return nil }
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

    /// 開かず、検索エンジンへも送らない入力か（検索の行・検索候補の取得も出さない）。読み込まないスキームか、ローカルのパス
    static func isRefused(_ raw: String) -> Bool {
        hasBlockedScheme(raw) || isLocalPath(raw)
    }

    /// 読み込まないスキーム（`file:`・`javascript:`・`data:`・`about:config` など）で始まる入力か。`file:` で始まる入力は
    /// 空白を含んでも当たる（`file:/Users/a/My File.pdf`）。ほかは 1 語の入力（`javascript:alert(1)`・`data:text/html,…`）と、
    /// `スキーム://` の形の入力だけ。空白を含むほかの入力（`about: python`・`data: 2024 report`・
    /// `javascript:void(0) とは`）は検索の語として扱い、当たらない。`about:blank`・`mailto:`・`localhost:3000` なども当たらない
    static func hasBlockedScheme(_ raw: String) -> Bool {
        let input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if input.lowercased().hasPrefix("file:") { return true }
        guard let colon = input.firstIndex(of: ":") else { return false }
        let scheme = input[..<colon].lowercased()
        guard scheme.range(of: #"^[a-z][a-z0-9+.\-]*$"#, options: .regularExpression) != nil else { return false }
        let rest = input[input.index(after: colon)...]
        if input.contains(where: \.isWhitespace), !rest.hasPrefix("//") { return false }
        if scheme == "about" {
            // about:blank・about:srcdoc は開く。それ以外の about: は読み込まない
            let page = rest.prefix { $0 != "?" && $0 != "#" }.lowercased()
            return !URLSchemePolicy.internalPages.contains(page)
        }
        return URLSchemePolicy.blockedSchemes.contains(scheme) || scheme.hasPrefix("webkit-") || scheme.hasPrefix("x-apple-")
    }

    /// スキームのないローカルのパス。空白で区切った最初の語が `localPathPrefixes`（`/Users/`・`~/` など）で始まるか `~` だけのもの
    /// （`/Users/a/Library/Application Support/…` のように、macOS のパスはよく空白を含む）と、1 語で `/` で始まるもの。
    /// `/r/apple subreddit` のように、ほかの `/` で始まり空白を含むものは検索の語
    static func isLocalPath(_ raw: String) -> Bool {
        let input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return false }
        if input.hasPrefix("/"), !input.contains(where: \.isWhitespace) { return true }
        let first = input.prefix { !$0.isWhitespace }.lowercased()
        return first == "~" || localPathPrefixes.contains { first.hasPrefix($0) }
    }

    /// ローカルのパスとみなす最初の語の始まり（小文字で比べる。macOS のファイルシステムは大文字と小文字を区別しない）。
    /// 最初の語が `~` だけのものも当たる（`~user` は当たらない）
    static let localPathPrefixes = ["/users/", "/volumes/", "/private/", "/system/", "/library/", "/applications/", "/tmp/", "/var/", "/opt/", "~/"]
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
