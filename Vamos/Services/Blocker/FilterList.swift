import Foundation

/// 使うフィルタリスト（9.10）。同梱の版を作るスクリプトと、アプリの自動更新の両方がこれを使う
struct FilterSource: Sendable, Equatable {
    var name: String
    var url: URL
    /// `trusted-` で始まるスクリプトを使ってよいか（uBlock Origin が自分のリストにだけ許すのと同じ）
    var trusted: Bool

    static let all: [FilterSource] = [
        .init(name: "easylist", url: URL(string: "https://easylist.to/easylist/easylist.txt")!, trusted: false),
        .init(name: "easyprivacy", url: URL(string: "https://easylist.to/easylist/easyprivacy.txt")!, trusted: false),
        // 日本語のサイトの広告。uBlock Origin 向けの版（スクリプトの差し込みを含む）
        .init(name: "adguard-japanese", url: URL(string: "https://filters.adtidy.org/extension/ublock/filters/7.txt")!, trusted: false),
        // 広告ブロックの検出への対策と YouTube の多くは uBlock のリストにある
        .init(name: "ublock-filters", url: URL(string: "https://ublockorigin.github.io/uAssets/filters/filters.txt")!, trusted: true),
        .init(name: "ublock-privacy", url: URL(string: "https://ublockorigin.github.io/uAssets/filters/privacy.txt")!, trusted: true),
        .init(name: "ublock-unbreak", url: URL(string: "https://ublockorigin.github.io/uAssets/filters/unbreak.txt")!, trusted: true),
        .init(name: "ublock-quick-fixes", url: URL(string: "https://ublockorigin.github.io/uAssets/filters/quick-fixes.txt")!, trusted: true),
    ]
}

/// uBlock Origin の前処理（`!#if 条件` 〜 `!#else` 〜 `!#endif`）。条件の偽の範囲の行を除く。`!#include` は読まない
enum FilterPreprocessor {
    /// 真とする名前。Vamos は WebKit で動く uBlock Origin 相当として扱う（HTML の書き換えはできない）
    static let environment: Set<String> = ["ext_ublock", "env_safari", "cap_user_stylesheet"]

    static func lines(_ text: String) -> [Substring] {
        var out: [Substring] = []
        out.reserveCapacity(text.count / 40)
        // 入れ子の各段が真か
        var stack: [Bool] = []
        var active = true
        for raw in text.split(whereSeparator: \.isNewline) {
            if raw.hasPrefix("!#") {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("!#if ") {
                    stack.append(active)
                    active = active && evaluate(String(line.dropFirst(5)))
                } else if line.hasPrefix("!#else") {
                    let parent = stack.last ?? true
                    active = parent && !active
                } else if line.hasPrefix("!#endif") {
                    active = stack.popLast() ?? true
                }
                continue
            }
            if active { out.append(raw) }
        }
        return out
    }

    /// `a && !(b || c)` の形を評価する。知らない名前は偽
    static func evaluate(_ expression: String) -> Bool {
        var tokens: [String] = []
        var current = ""
        for c in expression {
            if "()!".contains(c) || c == " " {
                if !current.isEmpty { tokens.append(current); current = "" }
                if c != " " { tokens.append(String(c)) }
            } else if c == "&" || c == "|" {
                if !current.isEmpty, current != String(c) { tokens.append(current); current = "" }
                current.append(c)
                if current.count == 2 { tokens.append(current); current = "" }
            } else {
                current.append(c)
            }
        }
        if !current.isEmpty { tokens.append(current) }
        var index = 0
        func or() -> Bool {
            var value = and()
            while index < tokens.count, tokens[index] == "||" { index += 1; value = and() || value }
            return value
        }
        func and() -> Bool {
            var value = unary()
            while index < tokens.count, tokens[index] == "&&" { index += 1; value = unary() && value }
            return value
        }
        func unary() -> Bool {
            guard index < tokens.count else { return false }
            let token = tokens[index]
            index += 1
            if token == "!" { return !unary() }
            if token == "(" {
                let value = or()
                if index < tokens.count, tokens[index] == ")" { index += 1 }
                return value
            }
            return environment.contains(token)
        }
        return or()
    }
}
