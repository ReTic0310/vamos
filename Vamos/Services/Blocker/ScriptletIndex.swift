import Foundation

/// `##+js(…)` のスクリプトの差し込み（uBlock Origin の書き方）を、ホスト名で引ける形にしたもの（9.10）。
/// 一覧から作って JSON で保存し、アプリはページを開くときにホスト名で引く。引くのはホスト名の後ろの部分と、
/// 公開サフィックスを除いた部分（`example.*`）の辞書の参照だけで、規則の数によらず速い
struct ScriptletIndex: Codable, Sendable, Equatable {
    /// 呼び出し（名前と引数。名前は別名を正式な名前にしたもの）
    var calls: [[String]] = []
    /// 規則：呼び出しの番号と、除くドメイン
    struct Filter: Codable, Sendable, Equatable {
        var call: Int
        var not: [String]?
    }
    var filters: [Filter] = []
    /// ドメイン（`a.example.com`・`example.*`）→ 規則の番号
    var byDomain: [String: [Int]] = [:]
    /// ドメインを指定しない規則
    var generic: [Int] = []
    /// `#@#+js(…)` の例外：ドメイン → 外す呼び出しの番号（-1 はすべて）。ドメインなしは `""`
    var exceptions: [String: [Int]] = [:]
    /// 扱わなかった行の数（未対応のスクリプト、`trusted-` を許さないリストのもの、正規表現のドメイン）
    var discarded: Int = 0

    // MARK: - 対応するスクリプト

    /// 別名 → 正式な名前（uBlock Origin の scriptlets の別名と同じ）
    static let aliases: [String: String] = [
        "set": "set-constant", "trusted-set": "trusted-set-constant", "trusted-set-constant": "trusted-set-constant",
        "aopr": "abort-on-property-read", "aopw": "abort-on-property-write",
        "acs": "abort-current-script", "acis": "abort-current-script", "abort-current-inline-script": "abort-current-script",
        "aost": "abort-on-stack-trace", "abort-on-stack-trace": "abort-on-stack-trace",
        "json-prune": "json-prune", "json-prune-fetch-response": "json-prune-fetch-response", "json-prune-xhr-response": "json-prune-xhr-response",
        "trusted-replace-fetch-response": "trusted-replace-fetch-response", "trusted-rpfr": "trusted-replace-fetch-response",
        "trusted-replace-xhr-response": "trusted-replace-xhr-response",
        "no-fetch-if": "prevent-fetch", "prevent-fetch": "prevent-fetch",
        "no-xhr-if": "prevent-xhr", "prevent-xhr": "prevent-xhr",
        "nostif": "no-setTimeout-if", "no-setTimeout-if": "no-setTimeout-if", "prevent-setTimeout": "no-setTimeout-if", "setTimeout-defuser": "no-setTimeout-if",
        "nosiif": "no-setInterval-if", "no-setInterval-if": "no-setInterval-if", "prevent-setInterval": "no-setInterval-if", "setInterval-defuser": "no-setInterval-if",
        "aeld": "prevent-addEventListener", "addEventListener-defuser": "prevent-addEventListener", "prevent-addEventListener": "prevent-addEventListener",
        "ra": "remove-attr", "remove-attr": "remove-attr", "rc": "remove-class", "remove-class": "remove-class",
        "nano-stb": "adjust-setTimeout", "nano-setTimeout-booster": "adjust-setTimeout", "adjust-setTimeout": "adjust-setTimeout",
        "nano-sib": "adjust-setInterval", "nano-setInterval-booster": "adjust-setInterval", "adjust-setInterval": "adjust-setInterval",
        "noeval": "noeval", "silent-noeval": "noeval", "noeval-if": "noeval-if", "prevent-eval-if": "noeval-if",
        "set-cookie": "set-cookie", "set-local-storage-item": "set-local-storage-item", "set-session-storage-item": "set-session-storage-item",
        "remove-cookie": "remove-cookie", "cookie-remover": "remove-cookie",
        "nowoif": "no-window-open-if", "no-window-open-if": "no-window-open-if", "window.open-defuser": "no-window-open-if", "prevent-window-open": "no-window-open-if",
        "rmnt": "remove-node-text", "remove-node-text": "remove-node-text",
        "rpnt": "trusted-replace-node-text", "trusted-rpnt": "trusted-replace-node-text", "replace-node-text": "trusted-replace-node-text",
        "trusted-replace-node-text": "trusted-replace-node-text",
        "nobab": "nobab", "bab-defuser": "nobab", "nofab": "nofab", "fuckadblock.js-3.2.0": "nofab",
    ]

    /// 名前を正式な名前に。対応しないものは nil。`.js` は付けても付けなくてもよい
    static func canonicalName(_ raw: String) -> String? {
        var name = raw
        if name.hasSuffix(".js") { name.removeLast(3) }
        return aliases[name]
    }

    // MARK: - 読む

    /// 1 行を読む。`##+js(` を含まない行は nil
    struct Line: Equatable {
        var exception: Bool
        var include: [String]
        var exclude: [String]
        /// 正式な名前と引数。`#@#+js()` は空
        var call: [String]
    }

    static func parse(_ line: Substring) -> Line?? {
        let exception: Bool
        let range: Range<Substring.Index>
        if let r = line.range(of: "##+js(") {
            exception = false
            range = r
        } else if let r = line.range(of: "#@#+js(") {
            exception = true
            range = r
        } else {
            return nil
        }
        guard line.hasSuffix(")") else { return .some(nil) }
        guard let domains = scriptletDomains(line[..<range.lowerBound]) else { return .some(nil) }
        let body = line[range.upperBound..<line.index(before: line.endIndex)]
        let args = splitArguments(body)
        if args.isEmpty || (args.count == 1 && args[0].isEmpty) {
            return exception ? .some(Line(exception: true, include: domains.include, exclude: domains.exclude, call: [])) : .some(nil)
        }
        guard let name = canonicalName(args[0]) else { return .some(nil) }
        return .some(Line(exception: exception, include: domains.include, exclude: domains.exclude, call: [name] + args.dropFirst()))
    }

    /// `a.com,~b.a.com,example.*` → 含む・除く。正規表現のドメインと ASCII でないものは扱わない
    static func scriptletDomains(_ text: Substring) -> (include: [String], exclude: [String])? {
        var include: [String] = []
        var exclude: [String] = []
        for part in text.split(separator: ",") {
            var entry = part.trimmingCharacters(in: .whitespaces).lowercased()
            let negated = entry.hasPrefix("~")
            if negated { entry.removeFirst() }
            guard !entry.isEmpty, !entry.hasPrefix("/"),
                  entry.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "*" || $0 == "_") }) else { return nil }
            // `*` だけのものは「どこでも」
            if entry == "*" { continue }
            if negated { exclude.append(entry) } else { include.append(entry) }
        }
        return (include, exclude)
    }

    /// 引数を `,` で分ける。`\,` は `,`。前後の空白と、全体を囲む引用符を除く
    static func splitArguments(_ body: Substring) -> [String] {
        var args: [String] = []
        var current = ""
        var escaped = false
        for c in body {
            if escaped {
                if c != "," { current.append("\\") }
                current.append(c)
                escaped = false
            } else if c == "\\" {
                escaped = true
            } else if c == "," {
                args.append(current)
                current = ""
            } else {
                current.append(c)
            }
        }
        if escaped { current.append("\\") }
        args.append(current)
        return args.map { arg in
            let trimmed = arg.trimmingCharacters(in: .whitespaces)
            if trimmed.count >= 2, let first = trimmed.first, "'\"`".contains(first), trimmed.last == first {
                return String(trimmed.dropFirst().dropLast())
            }
            return trimmed
        }
    }

    // MARK: - 作る

    /// リストの本文（前処理のあとの行）を足す
    /// - Parameters:
    ///   - trusted: `trusted-` で始まるスクリプトを使ってよいリストか
    ///   - trustedScope: 取り直したリストの本文のとき、`trusted-` の規則を当ててよいドメイン（同梱の版の `trusted-` の規則が当たるもの。
    ///     `trustedDomains`）。ドメインを指定しない規則は使わず、この外のドメインは規則から除く（リストの配信元が乗っ取られても、
    ///     銀行など新しいサイトで任意のスクリプトを動かせないように）。nil は同梱の版（制限しない）
    mutating func add(lines: [Substring], trusted: Bool, trustedScope: Set<String>? = nil) {
        for raw in lines {
            guard raw.contains("+js(") else { continue }
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let parsed = Self.parse(Substring(line)) else { continue }
            guard var entry = parsed else { discarded += 1; continue }
            if let name = entry.call.first, name.hasPrefix("trusted-") {
                guard trusted else { discarded += 1; continue }
                if !entry.exception, let trustedScope {
                    // 範囲の外のドメインだけを除き、範囲の中のドメインが残れば使う（`~` の除外はそのまま）。
                    // ドメインを指定しない規則と、範囲の中のドメインが 1 つもない規則は使わない
                    let inScope = entry.include.filter { Self.covers(trustedScope, $0) }
                    guard !inScope.isEmpty else { discarded += 1; continue }
                    entry.include = inScope
                }
            }
            if entry.exception {
                let id = entry.call.isEmpty ? -1 : callID(entry.call)
                let keys = entry.include.isEmpty ? [""] : entry.include
                for key in keys where !(exceptions[key]?.contains(id) ?? false) { exceptions[key, default: []].append(id) }
                continue
            }
            let id = filters.count
            filters.append(Filter(call: callID(entry.call), not: entry.exclude.isEmpty ? nil : entry.exclude))
            if entry.include.isEmpty {
                generic.append(id)
            } else {
                for domain in entry.include { byDomain[domain, default: []].append(id) }
            }
        }
    }

    /// `trusted-` の規則が当たるドメイン（同梱の版から作り、取り直したリストの `trustedScope` にする）
    var trustedDomains: Set<String> {
        let trustedFilters = Set(filters.indices.filter { calls[filters[$0].call].first?.hasPrefix("trusted-") == true })
        return Set(byDomain.compactMap { domain, ids in ids.contains(where: trustedFilters.contains) ? domain : nil })
    }

    /// `domain` が `scope` のどれか、またはそのサブドメイン（`a.example.com` は `example.com` に含まれる。`example.*` も同じ）
    static func covers(_ scope: Set<String>, _ domain: String) -> Bool {
        var rest = Substring(domain)
        while true {
            if scope.contains(String(rest)) { return true }
            guard let dot = rest.firstIndex(of: ".") else { return false }
            rest = rest[rest.index(after: dot)...]
            // 公開サフィックスだけ（`com`・`*`）には広げない（同梱の版にそういうドメインはないが、念のため）
            if !rest.contains(".") { return false }
        }
    }

    private var callIDs: [[String]: Int] = [:]
    private mutating func callID(_ call: [String]) -> Int {
        if callIDs.isEmpty, !calls.isEmpty {
            for (i, c) in calls.enumerated() { callIDs[c] = i }
        }
        if let id = callIDs[call] { return id }
        calls.append(call)
        callIDs[call] = calls.count - 1
        return calls.count - 1
    }

    enum CodingKeys: String, CodingKey {
        case calls, filters, byDomain, generic, exceptions, discarded
    }

    static func == (a: ScriptletIndex, b: ScriptletIndex) -> Bool {
        a.calls == b.calls && a.filters == b.filters && a.byDomain == b.byDomain && a.generic == b.generic && a.exceptions == b.exceptions
    }

    // MARK: - 確かめる

    /// 番号がすべて範囲の中か。ディスクから読んだ索引は、壊れていれば使わない（添字の範囲の外で落ちないように）
    var isValid: Bool {
        guard calls.allSatisfy({ !$0.isEmpty }),
              filters.allSatisfy({ calls.indices.contains($0.call) }),
              generic.allSatisfy(filters.indices.contains),
              byDomain.values.allSatisfy({ $0.allSatisfy(filters.indices.contains) }) else { return false }
        // 例外の -1 は「すべて」
        return exceptions.values.allSatisfy { $0.allSatisfy { $0 == -1 || calls.indices.contains($0) } }
    }

    // MARK: - 引く

    /// ホスト名に当てる鍵：ホスト名の後ろの部分（`a.b.example.co.jp`、`b.example.co.jp`、…）と、
    /// 公開サフィックスを除いた部分の `.*`（`a.b.example.*`、`b.example.*`、`example.*`）
    static func keys(for host: String, suffixes: PublicSuffixList = .shared) -> [String] {
        let host = host.lowercased()
        guard !host.isEmpty else { return [] }
        var keys: [String] = []
        var rest = Substring(host)
        while true {
            keys.append(String(rest))
            guard let dot = rest.firstIndex(of: ".") else { break }
            rest = rest[rest.index(after: dot)...]
        }
        if let domain = suffixes.registrableDomain(of: host), let dot = domain.firstIndex(of: ".") {
            // 公開サフィックス（`.co.jp`）の長さ
            let suffixLength = domain.distance(from: dot, to: domain.endIndex)
            let entity = host.dropLast(suffixLength)
            var part = Substring(entity)
            while true {
                keys.append(String(part) + ".*")
                guard let dot = part.firstIndex(of: ".") else { break }
                part = part[part.index(after: dot)...]
            }
        }
        return keys
    }

    /// そのホストで動かす呼び出しの番号（重なりなし、規則の順）
    func calls(for host: String, suffixes: PublicSuffixList = .shared) -> [Int] {
        let keys = Self.keys(for: host, suffixes: suffixes)
        let keySet = Set(keys)
        var excluded = Set(exceptions[""] ?? [])
        for key in keys { excluded.formUnion(exceptions[key] ?? []) }
        if excluded.contains(-1) { return [] }
        var ids: [Int] = generic
        for key in keys { ids += byDomain[key] ?? [] }
        ids.sort()
        var seen = Set<Int>()
        var out: [Int] = []
        for id in ids {
            let filter = filters[id]
            if let not = filter.not, not.contains(where: keySet.contains) { continue }
            guard !excluded.contains(filter.call), seen.insert(filter.call).inserted else { continue }
            out.append(filter.call)
        }
        return out
    }

    /// ドメインを指定しない規則だけ（どのホストか分からない枠で使う）
    func genericCalls() -> [Int] {
        let excluded = Set(exceptions[""] ?? [])
        if excluded.contains(-1) { return [] }
        var seen = Set<Int>()
        return generic.compactMap { id in
            let call = filters[id].call
            return !excluded.contains(call) && seen.insert(call).inserted ? call : nil
        }
    }
}
