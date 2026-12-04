import Foundation

/// Google Chrome の `~/Library/Application Support/Google/Chrome` を読む（9.12、F-06）。画面と状態から切り離し、テストできるようにする。
/// 移すのは、プロファイルごとのブックマーク・テーマカラー・サイトごとの拡大率（と、別に読む履歴）だけ。
/// パスワード・サイトの許可・Cookie・拡張機能・開いているタブは移さない（2026-12-04 利用者の判断）
/// - `Local State` の `profile.info_cache[<フォルダ名>]`：表示名（`name`）と色（`profile_color_seed`・`profile_highlight_color`）
/// - `<フォルダ名>/Bookmarks`：`roots.bookmark_bar`・`other`・`synced` の木。`type` が `url` か `folder`
/// - `<フォルダ名>/Preferences`：`browser.theme.user_color`（自分で選んだ色）、`partition.per_host_zoom_levels`（拡大率の段。倍率は 1.2 の累乗）
/// 色の数は ARGB の符号つき 32 ビット整数
enum ChromeImport {
    typealias Item = ArcImport.Item

    struct ImportedProfile: Equatable, Sendable {
        /// `Default`・`Profile 1` など
        var directory: String
        /// Chrome での表示名。なければフォルダ名
        var name: String
        /// `#rrggbb`。取れなければ nil
        var color: String?
        var bookmarkBar: [Item]
        var other: [Item]
        var mobile: [Item]
        /// ホスト名 → 倍率（1 でないものだけ）
        var zoom: [String: Double]

        /// ピン留めに置く形：ブックマークバーの先頭 `pinnedLimit` 件、残りはフォルダ「ブックマークバー」へ。
        /// 「その他のブックマーク」「モバイルのブックマーク」は、あればそれぞれフォルダにまとめる
        var pinned: [Item] {
            var items = Array(bookmarkBar.prefix(ChromeImport.pinnedLimit))
            if bookmarkBar.count > ChromeImport.pinnedLimit {
                items.append(Item(kind: .folder(name: String(localized: "ブックマークバー"), children: Array(bookmarkBar.dropFirst(ChromeImport.pinnedLimit)))))
            }
            if !other.isEmpty { items.append(Item(kind: .folder(name: String(localized: "その他のブックマーク"), children: other))) }
            if !mobile.isEmpty { items.append(Item(kind: .folder(name: String(localized: "モバイルのブックマーク"), children: mobile))) }
            return items
        }

        var bookmarkCount: Int { ArcImport.countTabs(bookmarkBar) + ArcImport.countTabs(other) + ArcImport.countTabs(mobile) }
    }

    struct Result: Equatable, Sendable {
        var profiles: [ImportedProfile]

        var bookmarkCount: Int { profiles.reduce(0) { $0 + $1.bookmarkCount } }
        var folderCount: Int { profiles.reduce(0) { $0 + ArcImport.countFolders($1.pinned) } }
        var zoomCount: Int { profiles.reduce(0) { $0 + $1.zoom.count } }
    }

    /// ブックマークバーのうち、ピン留めにそのまま置く数。9 件目からはフォルダへ入れる（サイドバーを埋めないため。利用者の判断）
    static let pinnedLimit = 8
    /// 1 つのプロファイルから読むブックマークの上限（壊れた・極端に大きいファイルで止まらないように）
    static let bookmarkLimit = 20_000
    static let zoomLimit = 10_000

    // MARK: - 読む

    /// - Parameters:
    ///   - localState: `Local State`。読めなければ、渡したフォルダ名をそのまま名前にする
    ///   - files: プロファイルのフォルダ名 → (`Bookmarks`, `Preferences`)。どちらも読めないフォルダは渡さない
    static func parse(localState: Data?, files: [String: (bookmarks: Data?, preferences: Data?)]) -> Result {
        let state = localState.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let profile = state?["profile"] as? [String: Any]
        let cache = profile?["info_cache"] as? [String: Any] ?? [:]
        // 並び順は Chrome のプロファイルの選択画面の順（`profiles_order`）。なければ Default を先に、ほかは名前順
        let order = (profile?["profiles_order"] as? [Any])?.compactMap { $0 as? String } ?? []
        let directories = files.keys.sorted { a, b in
            let (ia, ib) = (order.firstIndex(of: a) ?? .max, order.firstIndex(of: b) ?? .max)
            if ia != ib { return ia < ib }
            if (a == "Default") != (b == "Default") { return a == "Default" }
            return a.localizedStandardCompare(b) == .orderedAscending
        }
        return Result(profiles: directories.map { directory in
            let info = cache[directory] as? [String: Any] ?? [:]
            let preferences = files[directory]?.preferences.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let roots = files[directory]?.bookmarks.map(bookmarks) ?? (bar: [], other: [], mobile: [])
            let name = (info["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return ImportedProfile(
                directory: directory,
                name: name.flatMap { $0.isEmpty ? nil : $0 } ?? directory,
                color: color(info: info, preferences: preferences),
                bookmarkBar: roots.bar, other: roots.other, mobile: roots.mobile,
                zoom: preferences.map(zoom) ?? [:]
            )
        })
    }

    /// `Bookmarks` の 3 つの根。読めなければ空
    static func bookmarks(_ data: Data) -> (bar: [Item], other: [Item], mobile: [Item]) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let roots = json["roots"] as? [String: Any] else { return ([], [], []) }
        var budget = bookmarkLimit
        func build(_ node: Any, _ depth: Int) -> Item? {
            guard budget > 0, depth <= ArcImport.maxDepth, let node = node as? [String: Any] else { return nil }
            let name = (node["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            switch node["type"] as? String {
            case "url":
                // http・https・about:blank だけ（ブックマークレットの `javascript:` などは、開いたページの権限で動くので取り込まない）
                guard let raw = node["url"] as? String, let url = URL(string: raw), URLSchemePolicy.isRestorable(url) else { return nil }
                budget -= 1
                return Item(kind: .tab(url: url, title: name ?? raw, customTitle: nil))
            case "folder":
                budget -= 1
                return Item(kind: .folder(name: name ?? String(localized: "フォルダ"), children: children(node, depth + 1)))
            default:
                return nil
            }
        }
        func children(_ node: Any?, _ depth: Int) -> [Item] {
            ((node as? [String: Any])?["children"] as? [Any] ?? []).compactMap { build($0, depth) }
        }
        return (children(roots["bookmark_bar"], 0), children(roots["other"], 0), children(roots["synced"], 0))
    }

    /// プロファイルの色。自分で選んだ色（`browser.theme.user_color`）、前の版の色（`autogenerated.theme.color`）、
    /// プロファイルの色（`profile_color_seed`）、枠の色（`profile_highlight_color`）の順に、最初に取れたもの
    static func color(info: [String: Any], preferences: [String: Any]?) -> String? {
        let theme = (preferences?["browser"] as? [String: Any])?["theme"] as? [String: Any]
        let autogenerated = ((preferences?["autogenerated"] as? [String: Any])?["theme"] as? [String: Any])?["color"]
        for value in [theme?["user_color"], autogenerated, info["profile_color_seed"], info["profile_highlight_color"]] {
            if let hex = hex(argb: value) { return hex }
        }
        return nil
    }

    /// ARGB の符号つき 32 ビット整数 → `#rrggbb`。透明（アルファが 0）や範囲の外は nil
    static func hex(argb value: Any?) -> String? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let raw = number.int64Value
        guard raw >= Int64(Int32.min), raw <= Int64(UInt32.max), Double(raw) == number.doubleValue else { return nil }
        let bits = UInt32(truncatingIfNeeded: raw)
        guard bits >> 24 != 0 else { return nil }
        return ColorMath.hex(Double((bits >> 16) & 0xFF), Double((bits >> 8) & 0xFF), Double(bits & 0xFF))
    }

    /// `partition.per_host_zoom_levels`（区切り → ホスト → 段 か `{ zoom_level: 段 }`）。倍率 = 1.2 の段乗。
    /// Vamos で持てる範囲の倍率で、1 でないものだけ。ホスト名として正しくないキーは捨てる
    /// Chrome のファイルの上限（ふつうは数 MB まで。読む前に大きさを見て、巨大なファイルでメモリを使い切らない）
    static let fileLimit = 64 << 20

    nonisolated static func read(_ url: URL, limit: Int = fileLimit) -> Data? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false)),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.intValue, size <= limit else { return nil }
        return try? Data(contentsOf: url)
    }

    static func zoom(_ preferences: [String: Any]) -> [String: Double] {
        let partitions = ((preferences["partition"] as? [String: Any])?["per_host_zoom_levels"] as? [String: Any]) ?? [:]
        var result: [String: Double] = [:]
        // ふつうの区画（"x"）を先に読み、ほかの区画（アプリなど）は足りない分だけ足す（辞書の順で値が変わらないように）
        let order = partitions.keys.sorted { ($0 == "x" ? 0 : 1, $0) < ($1 == "x" ? 0 : 1, $1) }
        for name in order {
            guard let hosts = partitions[name] as? [String: Any] else { continue }
            for (host, value) in hosts.sorted(by: { $0.key < $1.key }) where result.count < zoomLimit && result[host.lowercased()] == nil {
                let level = (value as? NSNumber)?.doubleValue ?? ((value as? [String: Any])?["zoom_level"] as? NSNumber)?.doubleValue
                guard let level, level.isFinite, abs(level) < 50,
                      let key = SiteZoom.key(for: URL(string: "https://" + host)), key == host.lowercased() else { continue }
                var factor = pow(1.2, level)
                // Chrome の段（110% = 1.2^0.52…）は計算で端数が出るので、近い Vamos の段に寄せる
                if let step = SiteZoom.steps.first(where: { abs($0 - factor) < 0.01 }) { factor = step }
                guard SiteZoom.isValid(factor), !SiteZoom.isDefault(factor) else { continue }
                result[key] = (factor * 1000).rounded() / 1000
            }
        }
        return result
    }
}
