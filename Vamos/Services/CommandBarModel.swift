import Foundation

/// コマンドバーの候補（9.3）。画面から切り離して、並びと上限をテストできるようにする
struct Suggestion: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// その URL を開く
        case open(URL)
        /// 既定の検索エンジンで検索する
        case search(String)
        /// Tab でサイト内検索に入る
        case enterSite(SiteSearch)
        /// サイト内検索の結果を開く
        case siteSearch(SiteSearch, String)
        /// 開いているタブへ切り替える
        case switchTab(UUID)
        /// お気に入り・ピン留めを表示する
        case showItem(UUID)
        /// メニューの操作を実行する（`CommandBarModel.Action.id`）
        case action(String)
        /// 検索候補で検索する
        case suggestion(String)
    }

    var kind: Kind
    var title: String
    /// 「題名 — 短くした URL」の URL の側
    var detail: String?
    /// ファビコンを出す先
    var url: URL?

    var isSearchLike: Bool {
        switch kind {
        case .search, .suggestion, .siteSearch, .enterSite: true
        default: false
        }
    }

    var isOpenTab: Bool {
        if case .switchTab = kind { true } else { false }
    }
}

/// サイト内検索の対象（付録 B）
struct SiteSearch: Equatable, Sendable {
    var name: String
    var aliases: [String]
    var template: String

    func url(for query: String) -> URL? {
        URL(string: template.replacingOccurrences(of: "%s", with: CommandInput.encode(query)))
    }

    static let all: [SiteSearch] = [
        .init(name: "YouTube", aliases: ["youtube", "yt", "ユーチューブ"], template: "https://www.youtube.com/results?search_query=%s"),
        .init(name: "Google", aliases: ["google", "ぐーぐる"], template: "https://www.google.com/search?q=%s"),
        .init(name: String(localized: "Google 画像"), aliases: ["images", "画像"], template: "https://www.google.com/search?tbm=isch&q=%s"),
        .init(name: String(localized: "Google マップ"), aliases: ["maps", "地図", "マップ"], template: "https://www.google.com/maps/search/%s"),
        .init(name: "Gmail", aliases: ["gmail", "mail", "メール"], template: "https://mail.google.com/mail/u/0/#search/%s"),
        .init(name: String(localized: "Google ドライブ"), aliases: ["drive", "ドライブ"], template: "https://drive.google.com/drive/search?q=%s"),
        .init(name: "Wikipedia", aliases: ["wikipedia", "wiki", "ウィキペディア"], template: "https://ja.wikipedia.org/w/index.php?search=%s"),
        .init(name: "GitHub", aliases: ["github", "gh"], template: "https://github.com/search?q=%s"),
        .init(name: "Amazon", aliases: ["amazon", "アマゾン"], template: "https://www.amazon.co.jp/s?k=%s"),
        .init(name: "X", aliases: ["x", "twitter", "ツイッター"], template: "https://x.com/search?q=%s"),
        .init(name: "Reddit", aliases: ["reddit"], template: "https://www.reddit.com/search/?q=%s"),
        .init(name: "ChatGPT", aliases: ["chatgpt", "gpt"], template: "https://chatgpt.com/?q=%s"),
        .init(name: "Claude", aliases: ["claude"], template: "https://claude.ai/new?q=%s"),
        .init(name: "Perplexity", aliases: ["perplexity", "pplx"], template: "https://www.perplexity.ai/search?q=%s"),
        .init(name: "Stack Overflow", aliases: ["stackoverflow", "so"], template: "https://stackoverflow.com/search?q=%s"),
        .init(name: "MDN", aliases: ["mdn"], template: "https://developer.mozilla.org/ja/search?q=%s"),
        .init(name: "npm", aliases: ["npm"], template: "https://www.npmjs.com/search?q=%s"),
        .init(name: "Qiita", aliases: ["qiita"], template: "https://qiita.com/search?q=%s"),
        .init(name: "Zenn", aliases: ["zenn"], template: "https://zenn.dev/search?q=%s"),
        .init(name: "DeepL", aliases: ["deepl", "翻訳"], template: "https://www.deepl.com/translator#auto/ja/%s"),
        .init(name: "Spotify", aliases: ["spotify"], template: "https://open.spotify.com/search/%s"),
    ]

    /// 略称との完全一致、または 2 文字以上での名前・略称の前方一致（1 文字の略称は完全一致のときだけ）。
    /// 名前が重なるときは表の上にあるもの
    static func match(_ input: String) -> SiteSearch? {
        let query = input.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return nil }
        if let exact = all.first(where: { $0.aliases.contains(query) }) { return exact }
        guard query.count >= 2 else { return nil }
        return all.first { site in
            site.name.lowercased().hasPrefix(query) || site.aliases.contains { $0.count >= 2 && $0.hasPrefix(query) }
        }
    }
}

enum CommandBarModel {
    static let maxRows = 5
    /// 入力に一致する履歴から出す数（重複を除く前）
    static let historyLimit = 6
    /// 入力が空のときに、最近見たページから取る数
    static let recentHistoryLimit = maxRows * 2

    /// メニューの操作（6.5 のとおり、定義はメインメニューにだけある）
    struct Action: Equatable, Sendable {
        var id: String
        var title: String
    }

    /// 候補を集める材料
    struct Context {
        var state: BrowserState
        var spaceID: UUID
        var selectedTabID: UUID?
        var actions: [Action]
        /// 届いた検索候補（入力に対するもの）
        var suggestions: [String] = []
        /// 今のプロファイルの履歴（順不同）
        var history: [HistoryEntry] = []
        /// 履歴を探すための文字（`history` と同じ順の `historyKey`）。打つたびに作り直さないよう、1 回作って渡す。
        /// 数が合わなければ使わず、その場で作る
        var historyKeys: [HistoryKey] = []
        /// 履歴の索引（HistorySearch）で先に引いたもの。あれば `history` を探さずにこれを使う
        /// - recentHistory: 最近見たページ（新しい順。今のタブの URL を除いたもの）
        /// - historyMatches: 入力に一致する履歴（重みの高い順）
        var recentHistory: [HistoryEntry]?
        var historyMatches: [HistoryEntry]?
        /// インライン補完で選んだホスト名（先頭の行にする）
        var inlineHost: String?
        var now = Date()
    }

    // MARK: 入力が空のとき

    /// 今の Space で最近使ったタブを新しい順に
    static func recent(_ context: Context) -> [Suggestion] {
        guard let space = context.state.space(context.spaceID) else { return [] }
        let reachable = context.state.reachableTabIDs(in: space)
        let tabs = reachable.compactMap { context.state.tab($0) }
            .filter { $0.id != context.selectedTabID }
            .sorted { $0.lastActiveAt > $1.lastActiveAt }
        var rows = tabs.prefix(maxRows).map { tab in
            let isTab = space.tabs.contains { $0.id == tab.id }
            return Suggestion(kind: isTab ? .switchTab(tab.id) : .showItem(tab.id), title: tab.customTitle ?? tab.title, detail: shortURL(tab.url), url: tab.url)
        }
        // 足りない分を、今のプロファイルで最近見たページで埋める
        let current = context.selectedTabID.flatMap { context.state.tab($0)?.url.absoluteString }
        // 全件を並べ替えず、新しいものから必要な数だけ取る
        let recentHistory = context.recentHistory
            ?? top(recentHistoryLimit, of: context.history, by: { $0.lastVisit.timeIntervalSinceReferenceDate }) { current == nil || $0.url.absoluteString != current }
        rows += recentHistory.map(historyRow)
        return Array(dedupe(rows).prefix(maxRows))
    }

    /// URL を押したとき（入力をまだ変えていない）：先頭に今のタブ、続けて最近使ったタブ（Arc と同じ）
    static func currentTab(_ context: Context) -> [Suggestion] {
        guard let id = context.selectedTabID, let tab = context.state.tab(id) else { return recent(context) }
        // 今のタブには「タブに切り替え」を出さない（選ぶとそのまま閉じる）
        let current = Suggestion(kind: .showItem(id), title: tab.customTitle ?? tab.title, detail: nil, url: tab.url)
        return Array(([current] + recent(context)).prefix(maxRows))
    }

    private static func historyRow(_ entry: HistoryEntry) -> Suggestion {
        Suggestion(kind: .open(entry.url), title: entry.title.isEmpty ? shortURL(entry.url) : entry.title, detail: shortURL(entry.url), url: entry.url)
    }

    /// インライン補完（9.3）：空白も `/` も含まない入力が、ホスト名（`www.` を除く）の先頭に一致する履歴のうち、
    /// 重みの合計が最も高いサイトのホスト名
    static func completion(for raw: String, history: [HistoryEntry], now: Date = Date()) -> String? {
        guard let prefix = completionPrefix(raw) else { return nil }
        var scores: [String: Double] = [:]
        for entry in history where entry.host.hasPrefix(prefix) && entry.host != prefix {
            scores[entry.host, default: 0] += entry.decayedScore(at: now)
        }
        return scores.max { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) }?.key
    }

    /// インライン補完で、ホスト名の先頭と比べる文字（小文字、`www.` を除く）。補完しない入力なら nil
    static func completionPrefix(_ raw: String) -> String? {
        let input = raw.lowercased()
        guard !input.isEmpty, !input.contains(where: \.isWhitespace), !input.contains("/") else { return nil }
        let prefix = input.hasPrefix("www.") ? String(input.dropFirst(4)) : input
        return prefix.isEmpty ? nil : prefix
    }

    // MARK: 入力があるとき

    static func suggestions(for raw: String, _ context: Context) -> [Suggestion] {
        let input = raw.trimmingCharacters(in: .whitespaces)
        guard !input.isEmpty, let space = context.state.space(context.spaceID) else { return recent(context) }
        let engine = context.state.settings.searchEngine
        var rows: [Suggestion] = []

        // 1. インライン補完のサイト。なければ、URL として解釈できる入力
        if let host = context.inlineHost, let url = URL(string: "https://\(host)/") {
            rows.append(Suggestion(kind: .open(url), title: host, detail: nil, url: url))
        } else if let url = CommandInput.url(for: input, engine: engine), !isSearch(url, engine: engine) {
            rows.append(Suggestion(kind: .open(url), title: input, detail: nil, url: url))
        }
        // 2. 入力そのものの検索（`file:`・`javascript:` など読み込まないスキームの入力と、ローカルのパスは、検索エンジンへ送らない）
        if !CommandInput.isRefused(input) {
            rows.append(Suggestion(kind: .search(input), title: input, detail: String(localized: "\(engine.name) で検索"), url: nil))
        }
        // 3. サイト内検索
        if let site = SiteSearch.match(input) {
            rows.append(Suggestion(kind: .enterSite(site), title: String(localized: "\(site.name) で検索"), detail: "Tab", url: URL(string: site.template.replacingOccurrences(of: "%s", with: ""))))
        }
        let words = input.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        // 履歴と同じく、小文字にした題名と URL を別々に UTF-8 のバイト列で探す（アーカイブは 1000 件あり、打つたびに
        // 「題名 URL」をつないで `contains` すると Debug で数 ms かかる）。語は空白を含まないので、結果は「題名 URL」で探すのと同じ
        let needles = words.map { Array($0.utf8) }
        func matches(_ title: String, _ url: URL?) -> Bool {
            let title = title.lowercased()
            var urlText: String?
            return needles.allSatisfy { needle in
                if title.utf8Contains(needle) { return true }
                if urlText == nil { urlText = url?.absoluteString.lowercased() ?? "" }
                return urlText!.utf8Contains(needle)
            }
        }
        // 4. 今の Space で開いているタブ
        rows += space.tabs.filter { matches($0.customTitle ?? $0.title, $0.url) }.prefix(4).map {
            Suggestion(kind: .switchTab($0.id), title: $0.customTitle ?? $0.title, detail: shortURL($0.url), url: $0.url)
        }
        // 5. 今の Space のピン留めと、今のプロファイルのお気に入り
        let saved = space.pinned.flatMap(\.allTabs) + (context.state.profile(space.profileID)?.favorites ?? [])
        rows += saved.filter { matches($0.customTitle ?? $0.title, $0.savedURL ?? $0.url) }.prefix(3).map {
            Suggestion(kind: .showItem($0.id), title: $0.customTitle ?? $0.title, detail: shortURL($0.savedURL ?? $0.url), url: $0.savedURL ?? $0.url)
        }
        // 6. 操作
        rows += context.actions.filter { matches($0.title, nil) }.prefix(3).map {
            Suggestion(kind: .action($0.id), title: $0.title, detail: nil, url: nil)
        }
        // 7. 履歴（重みの高い順）。履歴は多い（10 万件など）ので、探す文字は前もって作ったものを使い、全件を並べ替えずに上位だけ取る
        if let matches = context.historyMatches {
            rows += matches.prefix(historyLimit).map(historyRow)
        } else {
            let keys = context.historyKeys.count == context.history.count ? context.historyKeys : context.history.map(historyKey)
            rows += top(historyLimit, of: zip(context.history, keys), by: { $0.0.decayedScore(at: context.now) }) { _, key in
                // 語は空白を含まないので、題名と URL のどちらかに入っていれば「題名 URL」に入っているのと同じ
                needles.allSatisfy { key.title.utf8Contains($0) || key.url.utf8Contains($0) }
            }.map { historyRow($0.0) }
        }
        // 8. アーカイブ（閉じたタブと、自動で移したタブ。9.5）。今の Space のプロファイルで閉じたものだけ
        // （ほかのプロファイル＝別のアカウントで見たページを出さない。どのプロファイルのものか分からないものも出さない）
        let archive = context.state.archive.filter { context.state.profileID(ofArchived: $0) == space.profileID }
        rows += archive.filter { matches($0.title, $0.url) }.prefix(2).map {
            Suggestion(kind: .open($0.url), title: $0.title, detail: String(localized: "アーカイブ・") + shortURL($0.url), url: $0.url)
        }
        // 9. 検索候補（入力と同じ語は除く）
        rows += context.suggestions.filter { $0.lowercased() != input.lowercased() }.prefix(4).map {
            Suggestion(kind: .suggestion($0), title: $0, detail: nil, url: nil)
        }
        return Array(dedupe(rows).prefix(maxRows))
    }

    /// サイト内検索のモード中：入力とその検索候補だけ。どれもそのサイトの検索結果を開く
    static func siteSuggestions(_ site: SiteSearch, _ raw: String, suggestions: [String]) -> [Suggestion] {
        let input = raw.trimmingCharacters(in: .whitespaces)
        guard !input.isEmpty else { return [] }
        let words = [input] + suggestions.filter { $0.lowercased() != input.lowercased() }.prefix(4)
        return words.prefix(maxRows).map { Suggestion(kind: .siteSearch(site, $0), title: $0, detail: nil, url: nil) }
    }

    /// 履歴を探すための、小文字にした題名と URL。別々に持つ（つないでから小文字にすると、日本語の題名で URL まで遅い道を通る）
    struct HistoryKey: Sendable {
        var title: String
        var url: String
    }

    static func historyKey(_ entry: HistoryEntry) -> HistoryKey {
        HistoryKey(title: entry.title.lowercased(), url: entry.url.absoluteString.lowercased())
    }

    /// `include` を満たすもののうち、`score` の高い順に `limit` 個。同じ値なら元の並びの順（安定な並べ替えの先頭と同じ）。
    static func top<T>(_ limit: Int, of items: some Sequence<T>, by score: (T) -> Double, where include: (T) -> Bool) -> [T] {
        guard limit > 0 else { return [] }
        var best: [(score: Double, item: T)] = []
        best.reserveCapacity(limit + 1)
        for item in items where include(item) {
            let value = score(item)
            if best.count == limit, let last = best.last, value <= last.score { continue }
            // 同じ値の後ろに入れる（先に出たものを前に保つ）
            let at = best.firstIndex { $0.score < value } ?? best.count
            best.insert((value, item), at: at)
            if best.count > limit { best.removeLast() }
        }
        return best.map(\.item)
    }

    /// 同じ URL は先に出たものだけを残す
    private static func dedupe(_ rows: [Suggestion]) -> [Suggestion] {
        var seen = Set<String>()
        return rows.filter { row in
            guard let url = row.url, !row.isSearchLike else { return true }
            return seen.insert(url.absoluteString).inserted
        }
    }

    private static func isSearch(_ url: URL, engine: SearchEngine) -> Bool {
        url.absoluteString.hasPrefix(engine.searchTemplate.replacingOccurrences(of: "%s", with: ""))
    }

    /// `https://` と `www.` を除き、40 文字を超えるものは中ほどを「…」で省く
    static func shortURL(_ url: URL) -> String {
        var text = url.absoluteString
        for prefix in ["https://", "http://"] where text.hasPrefix(prefix) { text.removeFirst(prefix.count) }
        if text.hasPrefix("www.") { text.removeFirst(4) }
        if text.hasSuffix("/") { text.removeLast() }
        guard text.count > 40 else { return text }
        return String(text.prefix(24)) + "…" + String(text.suffix(15))
    }

    /// 検索候補の取得先（9.3）
    static func suggestURL(for input: String, engine: SearchEngine) -> URL? {
        // 読み込まないスキームの入力とローカルのパスは、候補を取りに送らない
        guard !CommandInput.isRefused(input), !isPotentiallyPrivate(input) else { return nil }
        let q = CommandInput.encode(input)
        return engine == .duckDuckGo
            ? URL(string: "https://duckduckgo.com/ac/?type=list&q=\(q)")
            : URL(string: "https://suggestqueries.google.com/complete/search?client=firefox&hl=ja&q=\(q)")
    }

    /// 検索候補の取得へ送らない入力か（Chrome の IsQueryPotentiallyPrivate と同じ考え。9.3、N-08）。URL として開く入力のうち、
    /// パス・クエリ・断片・ユーザー名・ポートを含むもの（ワンタイムのログインのリンク、パスワードの再設定、共有のリンク、社内の URL）と、
    /// 公開されていないホスト（IP アドレス・localhost・ドットのない名前・登録可能なドメインのない名前）のもの、http(s) 以外のスキームのもの。
    /// ホストだけの公開のサイト（`example.com`）と、検索の語は送る
    static func isPotentiallyPrivate(_ input: String) -> Bool {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = CommandInput.url(for: text, engine: .google), url != SearchEngine.google.searchURL(for: text) else { return false }
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return true }
        guard let host = url.host(percentEncoded: true)?.lowercased(), !host.isEmpty else { return true }
        if url.user(percentEncoded: true) != nil || url.password(percentEncoded: true) != nil || url.port != nil { return true }
        let path = url.path(percentEncoded: true)
        if !(path.isEmpty || path == "/") || url.query(percentEncoded: true) != nil || url.fragment(percentEncoded: true) != nil { return true }
        if PublicSuffixList.isIPAddress(host) || host == "localhost" || host.hasSuffix(".localhost") || !host.contains(".") { return true }
        return PublicSuffixList.shared.registrableDomain(of: host) == nil
    }

    /// 応答は JSON の配列で、2 番目の要素が候補の文字列の配列
    static func parseSuggestions(_ data: Data) -> [String] {
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [Any], array.count > 1 else { return [] }
        return (array[1] as? [String]) ?? []
    }
}

extension String {
    /// UTF-8 のバイトの並びとして含むか。`contains` より桁違いに速い（10 万件の履歴を打つたびに調べる）。
    /// 文字の区切りや正規化の違いは見ないが、入力も題名もふつうは NFC なので、結果は `contains` と同じになる
    func utf8Contains(_ needle: [UInt8]) -> Bool {
        guard let first = needle.first else { return true }
        var text = self
        return text.withUTF8 { bytes in
            let count = needle.count
            guard bytes.count >= count else { return false }
            var i = 0
            let last = bytes.count - count
            while i <= last {
                if bytes[i] == first {
                    var j = 1
                    while j < count && bytes[i + j] == needle[j] { j += 1 }
                    if j == count { return true }
                }
                i += 1
            }
            return false
        }
    }
}
