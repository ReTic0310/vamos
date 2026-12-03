import AppKit
import Foundation

/// Arc の `StorableSidebar.json` を読む（9.12、F-06）。画面と状態から切り離し、テストできるようにする。
/// 形式は Roa の `lib/arc-import.js` と同じ読み方：
/// - `sidebar.containers` のうち `spaces` と `items` を持つものが取り込み元。複数あるときは、名前のある Space と項目が
///   いちばん多いものを選ぶ（Arc が一時的なウィンドウのために、ほぼ空の入れ物を先に置くことがある【実測 2026-12-03】）
/// - 配列は Swift の Codable 由来で「キー、値、キー、値…」と交互に並ぶ
/// - `item.data` は `tab`（タブ）、`list`（フォルダ）、それ以外（中身だけを展開する）
/// - プロファイルの表示名は `User Data/Local State` の `profile.info_cache[<フォルダ名>].name`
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
        /// `nil` は Arc の既定のプロファイル。ほかは Arc のプロファイルのフォルダ名（`Profile 3` など）
        var profile: String?
        var pinned: [Item]
        /// Arc の Space の ID（同じものを 2 回取り込まないため）
        var arcID: String? = nil
        /// 2・3 色目・外観・粒子・濃さ。取れなければ nil（既定）
        var theme: SpaceTheme? = nil
        /// `symbol:…` か `emoji:…`。取れなければ nil
        var icon: String? = nil
        /// ピン留めしていないタブ（Arc の「今日のタブ」）。入れ子はなく、タブだけ
        var today: [Item] = []
    }

    struct Result: Equatable, Sendable {
        var spaces: [ImportedSpace]
        /// プロファイル（`nil` は既定）ごとのお気に入り
        var favorites: [String?: [Item]]
        /// プロファイルのフォルダ名 → 表示名（Local State から。読めなければ空）
        var profileNames: [String: String] = [:]

        /// 既定以外のプロファイルのフォルダ名（出てきた順、重ねない）
        var customProfiles: [String] {
            var seen: [String] = []
            for name in spaces.compactMap(\.profile) + favorites.keys.compactMap({ $0 }).sorted() where !seen.contains(name) {
                seen.append(name)
            }
            return seen
        }

        /// Vamos で使う名前。表示名がなければフォルダ名
        func displayName(_ profile: String) -> String {
            profileNames[profile].flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 } ?? profile
        }

        var pinnedCount: Int { spaces.reduce(0) { $0 + ArcImport.countTabs($1.pinned) } }
        var folderCount: Int { spaces.reduce(0) { $0 + ArcImport.countFolders($1.pinned) } }
        var todayCount: Int { spaces.reduce(0) { $0 + $1.today.count } }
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

    // MARK: - 読む

    /// - Parameter localState: `User Data/Local State`（プロファイルの表示名を読む）。なければフォルダ名のまま
    static func parse(_ data: Data, localState: Data? = nil) throws -> Result {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.notJSON }
        let containers = ((json["sidebar"] as? [String: Any])?["containers"] as? [Any] ?? [])
            .compactMap { $0 as? [String: Any] }
            .filter { $0["spaces"] is [Any] && $0["items"] is [Any] }
        guard let container = containers.max(by: { score($0) < score($1) }) else { throw Failure.notSidebar }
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
                // http・https・about:blank だけ（`javascript:` などは、戻したときに表示中のページの権限で動くので取り込まない）
                guard let raw = tab["savedURL"] as? String, let url = URL(string: raw), URLSchemePolicy.isRestorable(url) else { return [] }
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
            guard let arcID = space["id"] as? String else { continue }
            let ids = pairs(space["containerIDs"])
            let pinnedID = ids.first { ($0.0 as? String) == "pinned" }?.1 as? String
            let unpinnedID = ids.first { ($0.0 as? String) == "unpinned" }?.1 as? String
            let customInfo = space["customInfo"] as? [String: Any]
            let background = background(customInfo?["windowTheme"])
            spaces.append(ImportedSpace(
                name: (space["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Space",
                color: background?.colors.first ?? fallbackColor,
                profile: profileName(space["profile"]),
                pinned: children(of: pinnedID),
                arcID: arcID,
                theme: background?.theme,
                icon: icon(customInfo?["iconType"]),
                today: tabsOnly(children(of: unpinnedID))
            ))
        }

        var favorites: [String?: [Item]] = [:]
        for (profile, id) in pairs(container["topAppsContainerIDs"]) {
            guard let id = id as? String else { continue }
            let tabs = children(of: id).filter { if case .tab = $0.kind { true } else { false } }
            favorites[profileName(profile), default: []].append(contentsOf: tabs)
        }
        return Result(spaces: spaces, favorites: favorites, profileNames: localState.map(profileNames) ?? [:])
    }

    /// 入れ物の確からしさ：名前のある Space の数、次に項目の数
    private static func score(_ container: [String: Any]) -> (Int, Int) {
        let spaces = (container["spaces"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
        let titled = spaces.filter { !(($0["title"] as? String) ?? "").isEmpty }.count
        return (titled, (container["items"] as? [Any])?.count ?? 0)
    }

    /// Chromium の `Local State` から、プロファイルのフォルダ名 → 表示名
    static func profileNames(_ data: Data) -> [String: String] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cache = (json["profile"] as? [String: Any])?["info_cache"] as? [String: Any] else { return [:] }
        var names: [String: String] = [:]
        for (directory, info) in cache {
            if let name = (info as? [String: Any])?["name"] as? String, !name.isEmpty { names[directory] = name }
        }
        return names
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

    /// フォルダを外してタブだけを並べる（今日のタブには入れ子がない。分割などの入れ物の中身は出す）
    private static func tabsOnly(_ items: [Item]) -> [Item] {
        items.flatMap { item -> [Item] in
            switch item.kind {
            case .tab: [item]
            case .folder(_, let children): tabsOnly(children)
            }
        }
    }

    // MARK: - 配色（9.12 の表）

    /// `customInfo.windowTheme.background.single._0` から色と配色を読む
    /// - 単色 `blendedSingleColor._0.color`、グラデーション `blendedGradient._0.baseColors`（最大 3 色）
    /// - `modifiers.intensityFactor` → 濃さ、`modifiers.noiseFactor` → 粒子（どちらも 0〜1）
    /// - `contentOverBackgroundAppearance`（`light`・`dark`）→ 外観
    static func background(_ windowTheme: Any?) -> (colors: [String], theme: SpaceTheme)? {
        let single = (((windowTheme as? [String: Any])?["background"] as? [String: Any])?["single"] as? [String: Any])?["_0"] as? [String: Any]
        let style = ((single?["style"] as? [String: Any])?["color"] as? [String: Any])?["_0"] as? [String: Any]
        var colors: [String] = []
        var modifiers: [String: Any]?
        if let one = (style?["blendedSingleColor"] as? [String: Any])?["_0"] as? [String: Any] {
            colors = [hex(one["color"])].compactMap { $0 }
            modifiers = one["modifiers"] as? [String: Any]
        } else if let gradient = (style?["blendedGradient"] as? [String: Any])?["_0"] as? [String: Any] {
            colors = ((gradient["baseColors"] as? [Any]) ?? []).compactMap(hex)
            modifiers = gradient["modifiers"] as? [String: Any]
        }
        guard !colors.isEmpty else { return nil }
        colors = Array(colors.prefix(SpaceTheme.maxColors))
        var theme = SpaceTheme()
        theme.extra = Array(colors.dropFirst())
        if let intensity = (modifiers?["intensityFactor"] as? NSNumber)?.doubleValue { theme.intensity = intensity }
        if let noise = (modifiers?["noiseFactor"] as? NSNumber)?.doubleValue { theme.grain = noise }
        switch single?["contentOverBackgroundAppearance"] as? String {
        case "light": theme.mode = .light
        case "dark": theme.mode = .dark
        default: theme.mode = .auto
        }
        return (colors, theme.sanitized)
    }

    private static func hex(_ value: Any?) -> String? {
        guard let c = value as? [String: Any] else { return nil }
        func channel(_ key: String) -> Double? { (c[key] as? NSNumber)?.doubleValue }
        guard let r = channel("red"), let g = channel("green"), let b = channel("blue") else { return nil }
        // extendedSRGB は 0〜1 の外に出ることがある
        func clamp(_ v: Double) -> Double { v.isFinite ? Swift.min(1, Swift.max(0, v)) * 255 : 0 }
        return ColorMath.hex(clamp(r), clamp(g), clamp(b))
    }

    // MARK: - アイコン

    /// Arc 独自のアイコン名 → SF Symbols。Arc の名前のほとんどは SF Symbols の名前そのもの
    static let iconAliases: [String: String] = [
        "planet": "globe.americas.fill", "grid": "square.grid.2x2.fill", "code": "chevron.left.forwardslash.chevron.right",
        "game": "gamecontroller.fill", "graduation": "graduationcap.fill", "github": "chevron.left.forwardslash.chevron.right",
        "music": "music.note", "terminal": "terminal.fill", "flask": "flask.fill", "cart": "cart.fill", "pencil": "pencil",
        "sun": "sun.max.fill", "globe": "globe",
    ]

    /// `customInfo.iconType`：`{ "icon": "<名前>" }` は記号、文字（絵文字）を持つものは絵文字
    static func icon(_ value: Any?, exists: (String) -> Bool = { NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil }) -> String? {
        guard let type = value as? [String: Any] else { return nil }
        if let name = (type["icon"] as? String)?.trimmingCharacters(in: .whitespaces), !name.isEmpty {
            let candidates = [iconAliases[name], name, name + ".fill"].compactMap { $0 }
            return candidates.first(where: exists).map { "symbol:" + $0 }
        }
        // 絵文字は名前の付いた入れ物の中の文字として入る（`emoji_v2`・`emoji` など）
        func text(_ v: Any) -> String? {
            if let s = v as? String { return s }
            if let d = v as? [String: Any] { return d.values.lazy.compactMap(text).first }
            return nil
        }
        for value in type.values {
            if let s = text(value)?.trimmingCharacters(in: .whitespaces), !s.isEmpty, !s.unicodeScalars.allSatisfy(\.isASCII) {
                return "emoji:" + String(s.prefix(1))
            }
        }
        return nil
    }

    // MARK: - 数える

    static func countTabs(_ items: [Item]) -> Int {
        items.reduce(0) { count, item in
            switch item.kind {
            case .tab: count + 1
            case .folder(_, let children): count + countTabs(children)
            }
        }
    }

    static func countFolders(_ items: [Item]) -> Int {
        items.reduce(0) { count, item in
            switch item.kind {
            case .tab: count
            case .folder(_, let children): count + 1 + countFolders(children)
            }
        }
    }
}
