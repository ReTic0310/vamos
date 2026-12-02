import Foundation

/// WebKit のコンテンツブロックの規則 1 つ（9.10）
struct ContentRule: Codable, Equatable, Sendable {
    struct Trigger: Codable, Equatable, Sendable {
        var urlFilter: String
        var urlFilterIsCaseSensitive: Bool?
        var resourceType: [String]?
        var loadType: [String]?
        var loadContext: [String]?
        var ifDomain: [String]?
        var unlessDomain: [String]?

        enum CodingKeys: String, CodingKey {
            case urlFilter = "url-filter"
            case urlFilterIsCaseSensitive = "url-filter-is-case-sensitive"
            case resourceType = "resource-type"
            case loadType = "load-type"
            case loadContext = "load-context"
            case ifDomain = "if-domain"
            case unlessDomain = "unless-domain"
        }
    }

    struct Action: Codable, Equatable, Sendable {
        var type: String
        var selector: String?
    }

    var trigger: Trigger
    var action: Action
}

/// Adblock Plus 形式のフィルタリストを WebKit の規則に変える（9.10）。アプリの実行中には使わず、`tools/update-blocker.sh` から使う。
/// 扱う構文：`||ホスト^`、`|`、`*`、`^`、`@@` の例外、`$third-party`、`$domain=`、`$match-case`、リソースの種類、`##セレクタ`。
/// それ以外（正規表現の規則、`#@#`、`#?#`、スクリプトの差し込み、`$csp`・`$redirect` などの未対応の指定）は捨てる。
/// 間違って広く止めるより、捨てて止めない側に倒す。
enum FilterConverter {
    /// 変換の決まりを変えたら上げる。アプリはこの番号とリストの版で、コンパイルし直すかを決める
    static let version = 3
    /// WebKit が 1 つのリストで受け付ける規則の上限【文献】
    static let ruleLimit = 150_000

    struct Output: Sendable {
        var rules: [ContentRule]
        var discarded: Int
        /// `! Version:` の値
        var listVersion: String?
    }

    static func convert(_ text: String) -> Output {
        var blocks: [ContentRule] = []
        var genericHiding: [ContentRule] = []
        var genericHideExceptions: [ContentRule] = []
        var siteHiding: [ContentRule] = []
        var elemHideExceptions: [ContentRule] = []
        var exceptions: [ContentRule] = []
        var discarded = 0
        var listVersion: String?

        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("[") { continue }
            if line.hasPrefix("!") {
                if listVersion == nil, line.hasPrefix("! Version:") {
                    listVersion = line.dropFirst("! Version:".count).trimmingCharacters(in: .whitespaces)
                }
                continue
            }
            if let rule = cosmetic(line) {
                if let rule = rule {
                    if rule.trigger.ifDomain == nil, rule.trigger.unlessDomain == nil { genericHiding.append(rule) } else { siteHiding.append(rule) }
                } else {
                    discarded += 1
                }
                continue
            }
            if line.hasPrefix("@@"), let hide = hidingException(String(line.dropFirst(2))) {
                if let rule = hide.rule {
                    if hide.genericOnly { genericHideExceptions.append(rule) } else { elemHideExceptions.append(rule) }
                } else {
                    discarded += 1
                }
                continue
            }
            if line.hasPrefix("@@") {
                let rules = network(String(line.dropFirst(2)), exception: true)
                if rules.isEmpty { discarded += 1 } else { exceptions += rules }
            } else {
                let rules = network(line, exception: false)
                if rules.isEmpty { discarded += 1 } else { blocks += rules }
            }
        }
        // ignore-previous-rules は、それより前の規則にしか効かない。並べ方で効く範囲を決める：
        // 汎用の隠す規則 → $generichide の例外（汎用の隠す規則だけを打ち消す）→ サイトの隠す規則 → $elemhide の例外（隠す規則をすべて打ち消す）
        // → 通信を止める規則 → 通信の例外と $document の例外（すべてを打ち消す）
        let rules = genericHiding + genericHideExceptions + siteHiding + elemHideExceptions + blocks + exceptions
        return Output(rules: rules, discarded: discarded, listVersion: listVersion)
    }

    /// `@@||example.com^$generichide`・`$elemhide`。そのページで隠す規則を使わない例外。
    /// これらの指定がなければ `nil`。あるが扱えなければ `rule` が `nil`
    static func hidingException(_ line: String) -> (genericOnly: Bool, rule: ContentRule?)? {
        guard let dollar = line.lastIndex(of: "$") else { return nil }
        let options = line[line.index(after: dollar)...].split(separator: ",").map { $0.lowercased() }
        let generic = options.contains("generichide") || options.contains("ghide")
        let all = options.contains("elemhide") || options.contains("ehide")
        guard generic || all else { return nil }
        let others = options.filter { !["generichide", "ghide", "elemhide", "ehide", "important"].contains($0) }
        guard others.isEmpty, let filter = urlFilter(String(line[..<dollar])), filter != ".*" else { return (!all, nil) }
        return (!all, ContentRule(trigger: .init(urlFilter: filter), action: .init(type: "ignore-previous-rules")))
    }

    // MARK: - 要素を隠す規則

    /// 要素を隠す規則でなければ `nil`。要素を隠す規則で扱えないものは `.some(nil)`
    static func cosmetic(_ line: String) -> ContentRule?? {
        for marker in ["#@#", "#?#", "#$#", "#%#", "#@?#", "#@$#"] where line.contains(marker) { return .some(nil) }
        guard let range = line.range(of: "##") else { return nil }
        let domainPart = String(line[..<range.lowerBound])
        let selector = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        guard isPlainSelector(selector), let domains = domains(domainPart, separator: ",") else { return .some(nil) }
        return .some(ContentRule(
            trigger: .init(urlFilter: ".*", ifDomain: domains.if, unlessDomain: domains.unless),
            action: .init(type: "css-display-none", selector: selector)
        ))
    }

    /// WebKit の CSS でそのまま使えそうなセレクタだけを通す（拡張の擬似クラスや HTML の絞り込みは捨てる）
    static func isPlainSelector(_ selector: String) -> Bool {
        guard !selector.isEmpty, !selector.hasPrefix("+js"), !selector.hasPrefix("^"), !selector.contains("{") else { return false }
        let extended = [":-abp-", ":contains(", ":has-text(", ":xpath(", ":upward(", ":remove(", ":style(", ":matches-css",
                        ":min-text-length(", ":watch-attr(", ":matches-path(", ":matches-attr(", ":others(", ":if(", ":if-not("]
        return !extended.contains { selector.contains($0) }
    }

    // MARK: - 通信を止める規則

    /// ABP の種類 → WebKit の種類。`raw` はすべての通信を含むので使わない（`$ping` を `raw` にして、
    /// よそのサイトへの fetch をすべて止めてしまい、YouTube のロゴなどが壊れた）
    private static let typeMap: [String: String] = [
        "script": "script", "image": "image", "stylesheet": "style-sheet", "css": "style-sheet", "font": "font",
        "media": "media", "xmlhttprequest": "fetch", "xhr": "fetch", "websocket": "websocket", "ping": "ping",
        "other": "other", "object": "other", "object-subrequest": "other",
    ]
    /// `$~script` など、除く指定のときの全体（ページそのものは含めない）
    private static let allTypes = ["image", "style-sheet", "script", "font", "fetch", "websocket", "ping", "other", "svg-document", "media"]

    /// 扱えなければ空
    static func network(_ line: String, exception: Bool) -> [ContentRule] {
        var pattern = line
        var options: [Substring] = []
        if let dollar = line.lastIndex(of: "$"), !line[line.index(after: dollar)...].contains("/") {
            pattern = String(line[..<dollar])
            options = line[line.index(after: dollar)...].split(separator: ",")
        }
        // 正規表現の規則
        if pattern.count > 2, pattern.hasPrefix("/"), pattern.hasSuffix("/") { return [] }

        var types: Set<String> = []
        var excludedTypes: Set<String> = []
        var subdocument = false
        var loadType: [String]?
        var ifDomain: [String]?
        var unlessDomain: [String]?
        var caseSensitive = false
        var documentException = false

        for option in options {
            let name = option.lowercased()
            switch name {
            case "third-party", "3p", "~first-party", "~1p": loadType = ["third-party"]
            case "~third-party", "~3p", "first-party", "1p": loadType = ["first-party"]
            case "match-case": caseSensitive = true
            case "important": break
            case "subdocument", "frame": subdocument = true
            case "document", "doc":
                guard exception else { return [] }
                documentException = true
            default:
                if name.hasPrefix("domain=") || name.hasPrefix("from=") {
                    let value = name.drop { $0 != "=" }.dropFirst()
                    guard let domains = domains(String(value), separator: "|") else { return [] }
                    ifDomain = domains.if
                    unlessDomain = domains.unless
                } else if let type = typeMap[name] {
                    types.insert(type)
                } else if name.hasPrefix("~"), let type = typeMap[String(name.dropFirst())] {
                    excludedTypes.insert(type)
                } else if name == "~subdocument" || name == "~frame" {
                    continue
                } else {
                    return []
                }
            }
        }

        // ページ全体の例外：`@@||example.com^$document`
        if documentException {
            guard let host = plainHost(pattern), types.isEmpty, !subdocument else { return [] }
            return [ContentRule(trigger: .init(urlFilter: ".*", ifDomain: ["*" + host]), action: .init(type: "ignore-previous-rules"))]
        }

        guard let filter = urlFilter(pattern) else { return [] }
        if !excludedTypes.isEmpty, types.isEmpty { types = Set(allTypes).subtracting(excludedTypes) }
        // 何にでも当たる規則は、サイトで絞ってあるときだけ（種類だけで絞ったものは、ping のほかは広すぎて壊しやすい）
        if filter == ".*", ifDomain == nil, unlessDomain == nil, !(types == ["ping"] && !subdocument) { return [] }

        let action = ContentRule.Action(type: exception ? "ignore-previous-rules" : "block")
        func rule(_ resourceTypes: [String]?, context: [String]?) -> ContentRule {
            ContentRule(trigger: .init(urlFilter: filter, urlFilterIsCaseSensitive: caseSensitive ? true : nil,
                                       resourceType: resourceTypes, loadType: loadType, loadContext: context,
                                       ifDomain: ifDomain, unlessDomain: unlessDomain),
                        action: action)
        }
        var rules: [ContentRule] = []
        if !types.isEmpty { rules.append(rule(types.sorted(), context: nil)) }
        // 埋め込みのページは、子の枠で読むページとして別の規則にする
        if subdocument { rules.append(rule(["document"], context: ["child-frame"])) }
        if types.isEmpty, !subdocument { rules.append(rule(nil, context: nil)) }
        return rules
    }

    /// ABP の書き方を WebKit の正規表現に。ASCII でないものは扱わない
    static func urlFilter(_ pattern: String) -> String? {
        guard pattern.allSatisfy(\.isASCII) else { return nil }
        var p = Substring(pattern)
        var out = ""
        var inHost = false
        if p.hasPrefix("||") {
            p = p.dropFirst(2)
            out = "^[^:]+://+([^:/]+\\.)?"
            inHost = true
        } else if p.hasPrefix("|") {
            p = p.dropFirst()
            out = "^"
        }
        var endAnchor = false
        if p.hasSuffix("|") {
            p = p.dropLast()
            endAnchor = true
        }
        // 先頭と末尾の * は意味がない
        if out.isEmpty { while p.hasPrefix("*") { p = p.dropFirst() } }
        if !endAnchor { while p.hasSuffix("*") { p = p.dropLast() } }
        if inHost, p.isEmpty { return nil }

        let chars = Array(p)
        for (i, c) in chars.enumerated() {
            let last = i == chars.count - 1
            switch c {
            case "*":
                out += ".*"
                inHost = false
            case "^":
                if inHost {
                    // ホストの直後はかならず / か :（ポート）が来る
                    out += "[/:]"
                } else if last, !endAnchor {
                    // 区切りの文字か、URL の終わり
                    out += "([/:?&=#].*)?$"
                } else {
                    out += "[/:?&=#]"
                }
                inHost = false
            case "/", "?", "#":
                inHost = false
                out += c == "?" ? "\\?" : String(c)
            case ".", "+", "(", ")", "[", "]", "{", "}", "\\", "$", "|":
                out += "\\" + String(c)
            default:
                out.append(c)
            }
        }
        if endAnchor { out += "$" }
        return out.isEmpty ? ".*" : out
    }

    /// `||example.com^` の形ならホスト
    static func plainHost(_ pattern: String) -> String? {
        guard pattern.hasPrefix("||") else { return nil }
        var host = pattern.dropFirst(2)
        if host.hasSuffix("^") { host = host.dropLast() }
        guard !host.isEmpty, host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }) else { return nil }
        return host.lowercased()
    }

    /// `a.com,~b.a.com` → if-domain か unless-domain。混ざっているもの、`google.*` のようなもの、ASCII でないものは扱わない（nil）。
    /// 空なら（nil, nil）
    static func domains(_ text: String, separator: Character) -> (if: [String]?, unless: [String]?)? {
        let entries = text.split(separator: separator).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
        if entries.isEmpty { return (nil, nil) }
        var positive: [String] = []
        var negative: [String] = []
        for entry in entries {
            let negated = entry.hasPrefix("~")
            let name = negated ? String(entry.dropFirst()) : entry
            guard !name.isEmpty, !name.hasSuffix(".*"), name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }) else { return nil }
            if negated { negative.append("*" + name) } else { positive.append("*" + name) }
        }
        if !positive.isEmpty, !negative.isEmpty { return nil }
        return positive.isEmpty ? (nil, negative) : (positive, nil)
    }

    /// 上限を超えるときは分ける。例外はどの部分にも付ける（同じリストの中でしか効かないため）
    static func split(_ rules: [ContentRule], limit: Int = ruleLimit) -> [[ContentRule]] {
        let exceptions = rules.filter { $0.action.type == "ignore-previous-rules" }
        let others = rules.filter { $0.action.type != "ignore-previous-rules" }
        let size = max(1, limit - exceptions.count)
        guard others.count > size else { return [rules] }
        return stride(from: 0, to: others.count, by: size).map { Array(others[$0..<min($0 + size, others.count)]) + exceptions }
    }
}
