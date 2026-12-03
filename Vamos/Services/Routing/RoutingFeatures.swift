import Foundation
import NaturalLanguage

/// 外部リンクの振り分け（9.15）の特徴量。URL と、分かればページの中身（題名・チャンネル・予定）から、
/// どの Space（＝どのアカウント）で使うかの手がかりを取り出す。純粋な関数だけを置く（テストしやすいように）
nonisolated enum RoutingFeatures {
    /// 特徴の種類
    enum Group: String, Codable, Sendable, CaseIterable {
        /// 登録可能なドメイン（youtube.com）
        case domain
        /// ホスト（docs.google.com）
        case host
        /// ホストとパスの先頭（github.com/org、github.com/org/repo）
        case path
        /// URL のアカウントの手がかり（authuser=1、/u/1/、Slack のチーム、GitHub の組織）
        case account
        /// 動画のチャンネル（YouTube の @handle）
        case channel
        /// ページの題名の語
        case title
        /// 会議の予定のカレンダー（アカウント）
        case calendar
        /// 会議の予定の題名・メモの語
        case event
        /// 送り元のアプリ
        case source
        /// 時間帯（平日の仕事の時間か）
        case time

        /// 時間帯だけでは決めない（どのサイトでも同じく効いてしまうため）。ほかは「そのリンクに固有の手がかり」
        var isSpecific: Bool { self != .time }
    }

    struct Feature: Hashable, Sendable {
        var group: Group
        /// 元の値（メモリの上だけ。保存するのはハッシュ）
        var key: String
        var value: Double
    }

    /// 会議の予定（カレンダーで、会議のリンクを含む予定）
    struct CalendarMatch: Equatable, Sendable {
        var title: String
        var notes: String
        /// カレンダーの識別子（どのアカウントのカレンダーか）
        var calendarID: String
        /// アカウント（カレンダーのソース。Google のアカウントなど）
        var account: String
    }

    /// URL のほかに分かったこと
    struct Content: Equatable, Sendable {
        var title: String?
        /// チャンネルのキー（@handle など。小文字）
        var channel: String?
        /// 人が読むチャンネル名（Apple Intelligence に渡すだけ。保存しない）
        var channelName: String?
        var event: CalendarMatch?

        init(title: String? = nil, channel: String? = nil, channelName: String? = nil, event: CalendarMatch? = nil) {
            self.title = title
            self.channel = channel
            self.channelName = channelName
            self.event = event
        }

        /// Apple Intelligence に判断させる材料があるか
        var hasText: Bool { title?.isEmpty == false || channelName?.isEmpty == false || event != nil }
    }

    // MARK: 取り出す

    /// - Parameters:
    ///   - source: 送り元のアプリのバンドル ID
    ///   - date: 開いた時刻（時間帯の特徴）
    static func extract(url: URL, content: Content? = nil, source: String? = nil, date: Date, calendar: Calendar = .current) -> [Feature] {
        var features: [Feature] = []
        func add(_ group: Group, _ key: String, _ value: Double = 1) {
            guard !key.isEmpty else { return }
            features.append(Feature(group: group, key: key, value: value))
        }
        if let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
           let rawHost = url.host()?.lowercased(), !rawHost.isEmpty {
            let host = rawHost.hasPrefix("www.") ? String(rawHost.dropFirst(4)) : rawHost
            let domain = PublicSuffixList.shared.registrableDomain(of: rawHost) ?? host
            add(.domain, domain)
            if host != domain { add(.host, host) }
            let segments = pathSegments(url)
            if let first = segments.first {
                add(.path, host + "/" + first)
                if segments.count > 1 { add(.path, host + "/" + first + "/" + segments[1]) }
            }
            for key in accountKeys(url: url, host: host, domain: domain) { add(.account, key) }
            if let channel = channelKey(url: url, host: host, domain: domain) { add(.channel, channel) }
        }
        if let channel = content?.channel, !features.contains(where: { $0.group == .channel && $0.key == channel }) {
            add(.channel, channel)
        }
        // 語は、数が多くても全体で 1 つ分の重さになるように（1/√n）
        let words = tokens(content?.title ?? "")
        for word in words { add(.title, word, 1 / Double(words.count).squareRoot()) }
        if let event = content?.event {
            add(.calendar, "cal:" + event.calendarID)
            add(.calendar, "acct:" + event.account.lowercased())
            let eventWords = tokens(event.title + " " + event.notes.prefix(300))
            for word in eventWords { add(.event, word, 1 / Double(eventWords.count).squareRoot()) }
        }
        if let source, !source.isEmpty { add(.source, source) }
        add(.time, timeBucket(date, calendar: calendar))
        // 同じ特徴は 1 つに
        var seen = Set<String>()
        return features.filter { seen.insert($0.group.rawValue + ":" + $0.key).inserted }
    }

    // MARK: URL

    /// パスの区切り。ID らしいもの（長い英数字、数字の多いもの）で止める（覚えても次に同じものは来ない）
    static func pathSegments(_ url: URL) -> [String] {
        var result: [String] = []
        for raw in url.pathComponents where raw != "/" {
            let segment = raw.lowercased()
            guard !looksLikeID(segment), segment.count <= 40,
                  segment.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || "@._~-+".unicodeScalars.contains($0) }) else { break }
            result.append(segment)
            if result.count == 2 { break }
        }
        return result
    }

    static func looksLikeID(_ segment: String) -> Bool {
        let digits = segment.filter(\.isNumber).count
        if digits >= 6 || (segment.count >= 8 && Double(digits) / Double(segment.count) > 0.3) { return true }
        // 長いランダムな英数字（ドキュメントの ID など）
        if segment.count >= 20, !segment.contains("-") || segment.count >= 32 { return true }
        return false
    }

    /// URL のうち、アカウントを指すもの（同じサイトでもアカウントで Space が分かれる）
    static func accountKeys(url: URL, host: String, domain: String) -> [String] {
        var keys: [String] = []
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func query(_ name: String) -> String? {
            items.first { $0.name.lowercased() == name }?.value.map { String($0.lowercased().prefix(64)) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        let segments = url.pathComponents.filter { $0 != "/" }.map { $0.lowercased() }
        let isGoogle = domain == "google.com" || domain == "youtube.com"
        if isGoogle {
            if let user = query("authuser") { keys.append("google:" + user) }
            // /mail/u/1/、/drive/u/1/、/u/1/
            if let index = segments.firstIndex(of: "u"), index + 1 < segments.count, Int(segments[index + 1]) != nil {
                keys.append("google:" + segments[index + 1])
            }
            if let hd = query("hd") { keys.append("google-hd:" + hd) }
        }
        if domain == "microsoft.com" || domain == "office.com" || domain == "live.com" || domain == "sharepoint.com" {
            if let tenant = query("tenantid") ?? query("tenant") ?? query("tid") { keys.append("ms:" + tenant) }
        }
        if domain == "slack.com" {
            // app.slack.com/client/T0123ABC/...、<workspace>.slack.com
            if let index = segments.firstIndex(of: "client"), index + 1 < segments.count { keys.append("slack:" + segments[index + 1]) }
            if host != "slack.com", host != "app.slack.com" { keys.append("slack:" + host) }
        }
        if domain == "notion.so" || domain == "notion.site", let first = segments.first, !looksLikeID(first) {
            keys.append("notion:" + first)
        }
        if domain == "github.com", let first = segments.first, !["orgs", "settings", "notifications", "pulls", "issues", "login", "search", "explore"].contains(first) {
            keys.append("github:" + first)
        }
        if domain == "github.com", segments.first == "orgs", segments.count > 1 { keys.append("github:" + segments[1]) }
        if domain == "figma.com", let index = segments.firstIndex(of: "team"), index + 1 < segments.count {
            keys.append("figma:" + segments[index + 1])
        }
        // どのサイトでも、組織・テナントを指す名前の値
        for name in ["org", "organization", "workspace", "team", "tenant"] {
            if let value = query(name) { keys.append("q:" + name + "=" + value) }
        }
        var seen = Set<String>()
        return keys.filter { seen.insert($0).inserted }
    }

    /// URL から分かるチャンネル（YouTube の /@handle、/channel/ID、/c/名前）
    static func channelKey(url: URL, host: String, domain: String) -> String? {
        guard domain == "youtube.com" else { return nil }
        let segments = url.pathComponents.filter { $0 != "/" }
        guard let first = segments.first else { return nil }
        if first.hasPrefix("@") { return "youtube:" + first.lowercased() }
        if (first == "channel" || first == "c" || first == "user"), segments.count > 1 { return "youtube:" + first + "/" + segments[1].lowercased() }
        return nil
    }

    /// oEmbed の author_url からチャンネルのキー（URL のものと同じ形）
    static func channelKey(authorURL: String?, authorName: String?) -> String? {
        if let authorURL, let url = URL(string: authorURL), let host = url.host()?.lowercased() {
            let domain = PublicSuffixList.shared.registrableDomain(of: host) ?? host
            if let key = channelKey(url: url, host: host, domain: domain) { return key }
        }
        guard let name = authorName?.lowercased().trimmingCharacters(in: .whitespaces), !name.isEmpty else { return nil }
        return "youtube-name:" + name
    }

    /// 会議のコード（Google Meet の abc-defg-hij、Zoom の会議 ID）。予定の中のリンクと突き合わせる
    static func meetingCode(_ url: URL) -> String? {
        guard let host = url.host()?.lowercased() else { return nil }
        let path = url.path.lowercased()
        if host == "meet.google.com" {
            let code = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if code.range(of: #"^[a-z]{3}-[a-z]{4}-[a-z]{3}$"#, options: .regularExpression) != nil { return code }
        }
        if host == "zoom.us" || host.hasSuffix(".zoom.us") {
            let parts = path.split(separator: "/")
            if let index = parts.firstIndex(where: { $0 == "j" || $0 == "w" }), index + 1 < parts.count, parts[index + 1].allSatisfy(\.isNumber) {
                return String(parts[index + 1])
            }
        }
        return nil
    }

    // MARK: 語

    private static let stopwords: Set<String> = [
        "the", "a", "an", "of", "and", "or", "to", "in", "on", "for", "with", "at", "by", "from", "is", "are", "be", "it", "this", "that",
        "youtube", "google", "meet", "official", "video", "new", "vs", "com", "www", "http", "https",
        "の", "に", "は", "を", "が", "と", "で", "も", "へ", "や", "から", "まで", "より", "です", "ます", "した", "する", "こと", "これ", "それ",
        "公式", "動画", "について",
    ]

    /// 題名の語（日本語も分ける）。小文字、ひらがな 1 文字・記号・数字だけのものは捨てる。多くて 24 語
    static func tokens(_ text: String) -> [String] {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        if let language = NLLanguageRecognizer.dominantLanguage(for: text) { tokenizer.setLanguage(language) }
        var words: [String] = []
        var seen = Set<String>()
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let word = text[range].lowercased()
            guard keep(word), seen.insert(word).inserted else { return true }
            words.append(word)
            return words.count < 24
        }
        return words
    }

    private static func keep(_ word: String) -> Bool {
        guard !stopwords.contains(word), word.count <= 30, !word.allSatisfy({ $0.isNumber || $0.isPunctuation || $0.isSymbol }) else { return false }
        let isASCII = word.unicodeScalars.allSatisfy(\.isASCII)
        if isASCII { return word.count >= 2 }
        // かな 1 文字は助詞などが多い
        if word.count == 1, word.unicodeScalars.allSatisfy({ (0x3040...0x30FF).contains($0.value) }) { return false }
        return true
    }

    // MARK: 時間帯

    /// 平日の 9〜18 時は "work"、それ以外の平日は "off"、土日は "weekend"
    static func timeBucket(_ date: Date, calendar: Calendar) -> String {
        if calendar.isDateInWeekend(date) { return "weekend" }
        let hour = calendar.component(.hour, from: date)
        return (9..<18).contains(hour) ? "work" : "off"
    }

    // MARK: ハッシュ

    /// 保存するのは特徴のハッシュだけ（URL・題名・語を残さない）。インストールごとの塩を混ぜる
    static func hash(_ feature: Feature, salt: UInt64) -> String {
        hash(feature.group.rawValue + "\u{1F}" + feature.key, salt: salt)
    }

    static func hash(_ text: String, salt: UInt64) -> String {
        // FNV-1a（64 ビット）。塩を最初に混ぜる
        var value: UInt64 = 0xcbf2_9ce4_8422_2325
        let prime: UInt64 = 0x100_0000_01b3
        withUnsafeBytes(of: salt.littleEndian) { bytes in
            for byte in bytes { value = (value ^ UInt64(byte)) &* prime }
        }
        for byte in text.utf8 { value = (value ^ UInt64(byte)) &* prime }
        let hex = String(value, radix: 16)
        return String(repeating: "0", count: 16 - hex.count) + hex
    }
}
