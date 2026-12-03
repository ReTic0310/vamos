import Foundation

/// Arc の `StorableSidebar.json` を読む（9.12、F-06）。画面と状態から切り離し、テストできるようにする。
/// 形式は Roa の `lib/arc-import.js` と同じ読み方：
/// - `sidebar.containers` のうち `spaces` と `items` を持つものが取り込み元
/// - 配列は Swift の Codable 由来で「キー、値、キー、値…」と交互に並ぶ
/// - `item.data` は `tab`（タブ）、`list`（フォルダ）、それ以外（中身だけを展開する）
enum ArcImport {
    struct Item: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case tab(url: URL, title: String, customTitle: String?)
            case folder(name: String, children: [Item])
        }

        var kind: Kind
    }

    struct ImportedSpace: Equatable, Sendable {
        var name: String
        /// `#rrggbb`。テーマの色が取れなければ灰色
        var color: String
        /// `nil` は Arc の既定のプロファイル
        var profile: String?
        var pinned: [Item]
    }

    struct Result: Equatable, Sendable {
        var spaces: [ImportedSpace]
        /// プロファイル（`nil` は既定）ごとのお気に入り
        var favorites: [String?: [Item]]

        /// 既定以外のプロファイルの名前（出てきた順、重ねない）
        var customProfiles: [String] {
            var seen: [String] = []
            for name in spaces.compactMap(\.profile) + favorites.keys.compactMap({ $0 }).sorted() where !seen.contains(name) {
                seen.append(name)
            }
            return seen
        }

        var pinnedCount: Int { spaces.reduce(0) { $0 + ArcImport.countTabs($1.pinned) } }
        var favoriteCount: Int { favorites.values.reduce(0) { $0 + $1.count } }
    }

    enum Failure: Error, Equatable {
        /// JSON として読めない
        case notJSON
        /// Space の一覧が見つからない（別のファイルを選んだ）
        case notSidebar
    }

    static let maxDepth = 30
    static let fallbackColor = "#c9c9cc"

    static func parse(_ data: Data) throws -> Result {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.notJSON }
        let containers = (json["sidebar"] as? [String: Any])?["containers"] as? [Any] ?? []
        guard let container = containers.compactMap({ $0 as? [String: Any] }).first(where: { $0["spaces"] is [Any] && $0["items"] is [Any] }) else {
            throw Failure.notSidebar
        }
        var items: [String: [String: Any]] = [:]
        for case let item as [String: Any] in container["items"] as? [Any] ?? [] {
            if let id = item["id"] as? String { items[id] = item }
        }

        // 同じ項目は 1 度だけたどる。自分や親を子に持つ壊れたファイルで、たどる数が指数的に増えて止まらなくならないように
        var visited = Set<String>()
        func build(_ id: String, _ depth: Int) -> [Item] {
            guard depth <= maxDepth, let item = items[id], visited.insert(id).inserted else { return [] }
            let data = item["data"] as? [String: Any] ?? [:]
            let childIDs = (item["childrenIds"] as? [Any])?.compactMap { $0 as? String } ?? []
            let title = (item["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            if let tab = data["tab"] as? [String: Any] {
                guard let raw = tab["savedURL"] as? String, let url = URL(string: raw), url.scheme != nil else { return [] }
                let saved = (tab["savedTitle"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                return [Item(kind: .tab(url: url, title: saved ?? title ?? raw, customTitle: title))]
            }
            if data["list"] != nil {
                return [Item(kind: .folder(name: title ?? String(localized: "フォルダ"), children: childIDs.flatMap { build($0, depth + 1) }))]
            }
            // splitView などの入れ物は中身だけを展開する（URL を持たないものは落ちる）
            return childIDs.flatMap { build($0, depth + 1) }
        }

        func children(of id: String?) -> [Item] {
            guard let id, let item = items[id] else { return [] }
            return ((item["childrenIds"] as? [Any])?.compactMap { $0 as? String } ?? []).flatMap { build($0, 0) }
        }

        // 並び順は spaces の配列そのもの
        var spaces: [ImportedSpace] = []
        for case let space as [String: Any] in container["spaces"] as? [Any] ?? [] {
            guard space["id"] is String else { continue }
            let ids = pairs(space["containerIDs"])
            let pinnedID = ids.first { ($0.0 as? String) == "pinned" }?.1 as? String
            let customInfo = space["customInfo"] as? [String: Any]
            spaces.append(ImportedSpace(
                name: (space["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Space",
                color: themeColor(customInfo?["windowTheme"]) ?? fallbackColor,
                profile: profileName(space["profile"]),
                pinned: children(of: pinnedID)
            ))
        }

        var favorites: [String?: [Item]] = [:]
        for (profile, id) in pairs(container["topAppsContainerIDs"]) {
            guard let id = id as? String else { continue }
            let tabs = children(of: id).filter { if case .tab = $0.kind { true } else { false } }
            favorites[profileName(profile), default: []].append(contentsOf: tabs)
        }
        return Result(spaces: spaces, favorites: favorites)
    }

    /// 「キー、値、キー、値…」を組にする
    private static func pairs(_ value: Any?) -> [(Any, Any)] {
        guard let array = value as? [Any] else { return [] }
        return stride(from: 0, to: array.count - 1, by: 2).map { (array[$0], array[$0 + 1]) }
    }

    /// `default` なら nil、ほかは `custom._0.directoryBasename`
    private static func profileName(_ value: Any?) -> String? {
        guard let profile = value as? [String: Any], profile["default"] == nil else { return nil }
        let custom = (profile["custom"] as? [String: Any])?["_0"] as? [String: Any]
        return (custom?["directoryBasename"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// テーマの最初の色（9.12 の表）
    private static func themeColor(_ value: Any?) -> String? {
        let background = ((value as? [String: Any])?["background"] as? [String: Any])?["single"] as? [String: Any]
        let style = (((background?["_0"] as? [String: Any])?["style"] as? [String: Any])?["color"] as? [String: Any])?["_0"] as? [String: Any]
        if let single = (style?["blendedSingleColor"] as? [String: Any])?["_0"] as? [String: Any] {
            return hex(single["color"])
        }
        if let gradient = (style?["blendedGradient"] as? [String: Any])?["_0"] as? [String: Any],
           let first = (gradient["baseColors"] as? [Any])?.first {
            return hex(first)
        }
        return nil
    }

    private static func hex(_ value: Any?) -> String? {
        guard let c = value as? [String: Any] else { return nil }
        func channel(_ key: String) -> Double? { (c[key] as? NSNumber)?.doubleValue }
        guard let r = channel("red"), let g = channel("green"), let b = channel("blue") else { return nil }
        return ColorMath.hex(r * 255, g * 255, b * 255)
    }

    static func countTabs(_ items: [Item]) -> Int {
        items.reduce(0) { count, item in
            switch item.kind {
            case .tab: count + 1
            case .folder(_, let children): count + countTabs(children)
            }
        }
    }
}
