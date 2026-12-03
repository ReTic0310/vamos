import Foundation

/// 広告ブロックの一式の目録（9.10）。同梱の版と、自動更新で作った版の両方がこの形で置かれる
struct BlockerManifest: Codable, Sendable, Equatable {
    struct List: Codable, Sendable, Equatable {
        var name: String
        var version: String
        var rules: Int
        var discarded: Int
        var scriptlets: Int?
    }
    var converter: Int
    /// 一式の名前。WebKit の規則の識別子にも使う（`vamos.<generation>.<n>`）
    var generation: String
    /// 規則のファイル（拡張子なし）。WebKit の 1 リストずつ
    var parts: [String]
    var lists: [List]
    /// 作った時刻（同梱の版は変換した時刻）
    var built: Date?

    static let scriptletFile = "scriptlets"
}

/// フィルタリストの本文から、WebKit の規則とスクリプトの差し込みの索引を作る。
/// 同梱の版を作るスクリプト（tools/convert-filters）と、アプリの自動更新が使う。メインスレッドの外で呼ぶ
enum BlockerBuild {
    struct Input: Sendable {
        var source: FilterSource
        var text: String
    }

    struct Output: Sendable {
        var parts: [[ContentRule]]
        var scriptlets: ScriptletIndex
        var lists: [BlockerManifest.List]
    }

    /// - Parameter trustedScope: 取り直したリストから作るとき、`trusted-` の規則を当ててよいドメイン（同梱の版の `trusted-` の規則が
    ///   当たるもの）。nil は同梱の版を作るとき（制限しない）。ScriptletIndex.add を参照
    static func build(_ inputs: [Input], trustedScope: Set<String>? = nil) -> Output {
        var collector = FilterConverter.Collector()
        var scriptlets = ScriptletIndex()
        let prepared = inputs.map { (input: $0, lines: FilterPreprocessor.lines($0.text)) }
        for item in prepared { collector.collectBadFilters(item.lines) }
        var lists: [BlockerManifest.List] = []
        for item in prepared {
            let stats = collector.add(lines: item.lines)
            let before = scriptlets.filters.count
            scriptlets.add(lines: item.lines, trusted: item.input.source.trusted, trustedScope: trustedScope)
            lists.append(.init(name: item.input.source.name, version: FilterConverter.listVersion(item.input.text) ?? "unknown",
                               rules: stats.rules, discarded: stats.discarded, scriptlets: scriptlets.filters.count - before))
        }
        return Output(parts: collector.finish(), scriptlets: scriptlets, lists: lists)
    }

    /// 本文が壊れていない（途中で切れた・HTML のエラーページ・空）かの目安
    static func looksValid(_ text: String, previousSize: Int?) -> Bool {
        let head = text.prefix(2000)
        guard text.utf8.count >= 1_000, head.contains("!"), !head.localizedCaseInsensitiveContains("<html"),
              !head.localizedCaseInsensitiveContains("<!doctype") else { return false }
        // 前の版の半分より小さければ、途中で切れたとみなす
        if let previousSize, text.utf8.count < previousSize / 2 { return false }
        return true
    }

    static func encode(_ rules: [ContentRule]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        return String(decoding: try encoder.encode(rules), as: UTF8.self)
    }
}
