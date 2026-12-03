import Foundation

// 要件定義書 7.1。保存されるのはこの木だけ（6.3）。
// 親への参照は持たず、行き先のない参照が生じない形にする（P-3）。
// WKWebView などの実行時のオブジェクトはここに入れない（TabRuntime がタブ ID をキーに持つ）。

struct BrowserState: Codable, Equatable, Sendable {
    static let currentFormatVersion = 1

    var formatVersion: Int
    var profiles: [Profile]
    var spaces: [Space]
    var activeSpaceID: UUID
    var archive: [ArchivedTab]
    var permissions: [SitePermission]
    /// 広告ブロックを切るホスト
    var blockerExceptions: [String]
    /// 削除待ちのデータストア（9.2）
    var pendingStoreRemovals: [UUID]
    var settings: Settings
}

struct Profile: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var name: String
    /// `WKWebsiteDataStore(forIdentifier:)` に渡す ID
    var dataStoreID: UUID
    var favorites: [Tab]
    /// サイトごとの拡大率（ホスト名 → 倍率。100% のものは持たない。9.0）。前の版の状態にはない
    var zoom: [String: Double]? = nil
}

struct Space: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var name: String
    /// `#RRGGBB`
    var color: String
    var profileID: UUID
    var pinned: [Node]
    var tabs: [Tab]
    /// その Space で最後に選んでいたタブ。お気に入りを指してもよい
    var selectedTabID: UUID?
    var split: Split?
    /// 配色の細かな設定（Arc の配色の画面）。ない（前の版の状態）なら既定
    var theme: SpaceTheme?
    /// 切り替え欄と区切り線に出すアイコン。`emoji:😀` か `symbol:star.fill`。なければ丸い印
    var icon: String?
}

/// Space の配色（9.2）。`Space.color` が 1 色目で、ここには 2・3 色目と、外観・粒子・濃さを持つ
struct SpaceTheme: Codable, Equatable, Sendable {
    enum Mode: String, Codable, Sendable {
        /// macOS の外観に従う
        case auto
        case light
        case dark
    }

    var mode: Mode = .auto
    /// 2・3 色目（`#RRGGBB`）。グラデーションになる
    var extra: [String] = []
    /// 粒子の量（0〜1）
    var grain: Double = 0.2
    /// 色の濃さ（0〜1）
    var intensity: Double = 0.8

    static let maxColors = 3

    /// 粒子と濃さを 0〜1 に収める。数でない値（NaN・無限大）は既定に戻す
    var sanitized: SpaceTheme {
        var theme = self
        let d = SpaceTheme()
        theme.grain = grain.isFinite ? Swift.min(1, Swift.max(0, grain)) : d.grain
        theme.intensity = intensity.isFinite ? Swift.min(1, Swift.max(0, intensity)) : d.intensity
        return theme
    }
}

struct Tab: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var url: URL
    /// ページの題名に追従する
    var title: String
    /// あればサイドバーではこちらを出す
    var customTitle: String?
    /// お気に入りとピン留めだけが持つ。登録時の URL で、ページを移動しても変わらない
    var savedURL: URL?
    var lastActiveAt: Date
}

struct Folder: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var name: String
    var isOpen: Bool
    var children: [Node]
}

/// ピン留めの中の項目。フォルダはピン留めの中にだけ置け、入れ子にできる
enum Node: Equatable, Identifiable, Sendable {
    case tab(Tab)
    case folder(Folder)

    var id: UUID {
        switch self {
        case .tab(let tab): tab.id
        case .folder(let folder): folder.id
        }
    }
}

struct Split: Codable, Equatable, Sendable {
    enum Side: String, Codable, Sendable { case left, right }

    var leftTabID: UUID
    var rightTabID: UUID
    var ratio: Double
    /// 操作の対象の側（9.13）。フォーカスの位置からは求めない
    var activeSide: Side
}

struct ArchivedTab: Codable, Equatable, Sendable {
    var url: URL
    var title: String
    var spaceID: UUID
    var archivedAt: Date
    var closedByUser: Bool
}

/// サイトの権限の決定 1 件。（プロファイル、オリジン、種類）ごと（9.9）
struct SitePermission: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable {
        case camera, microphone, notifications, geolocation

        var label: String {
            switch self {
            case .camera: "カメラ"
            case .microphone: "マイク"
            case .notifications: "通知"
            case .geolocation: "位置情報"
            }
        }
    }
    enum Decision: String, Codable, Sendable { case allow, deny }

    var profileID: UUID
    /// `https://example.com`（既定でないポートは付ける）
    var origin: String
    var kind: Kind
    var decision: Decision

    var id: String { "\(profileID.uuidString)|\(origin)|\(kind.rawValue)" }
}

struct Settings: Codable, Equatable, Sendable {
    var searchEngine: SearchEngine
    var suggestions: Bool
    /// nil は「しない」
    var archiveAfterHours: Int?
    var sidebarWidth: Double
    var sidebarPinned: Bool
    /// URL バーの出し方（10.2）
    var urlBar: URLBarMode = .hover
    /// Web インスペクタを使う（既定は切。設定の詳細）
    var webInspector = false
    /// はじめの案内を見終えた
    var welcomed = false

    static let `default` = Settings(
        searchEngine: .google,
        suggestions: true,
        archiveAfterHours: 12,
        sidebarWidth: 240,
        sidebarPinned: true,
        urlBar: .hover
    )

    private enum CodingKeys: String, CodingKey {
        case searchEngine, suggestions, archiveAfterHours, sidebarWidth, sidebarPinned, urlBar, webInspector, welcomed
    }

    init(searchEngine: SearchEngine, suggestions: Bool, archiveAfterHours: Int?, sidebarWidth: Double, sidebarPinned: Bool, urlBar: URLBarMode) {
        self.searchEngine = searchEngine
        self.suggestions = suggestions
        self.archiveAfterHours = archiveAfterHours
        self.sidebarWidth = sidebarWidth
        self.sidebarPinned = sidebarPinned
        self.urlBar = urlBar
    }

    /// あとから足した項目は、古い状態ファイルになくても既定値で読む
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Settings.default
        searchEngine = try c.decodeIfPresent(SearchEngine.self, forKey: .searchEngine) ?? d.searchEngine
        suggestions = try c.decodeIfPresent(Bool.self, forKey: .suggestions) ?? d.suggestions
        archiveAfterHours = try c.decodeIfPresent(Int.self, forKey: .archiveAfterHours)
        sidebarWidth = try c.decodeIfPresent(Double.self, forKey: .sidebarWidth) ?? d.sidebarWidth
        sidebarPinned = try c.decodeIfPresent(Bool.self, forKey: .sidebarPinned) ?? d.sidebarPinned
        urlBar = (try? c.decodeIfPresent(URLBarMode.self, forKey: .urlBar)) ?? d.urlBar
        webInspector = try c.decodeIfPresent(Bool.self, forKey: .webInspector) ?? false
        welcomed = try c.decodeIfPresent(Bool.self, forKey: .welcomed) ?? false
    }
}

/// URL バーの出し方（10.2）
enum URLBarMode: String, Codable, CaseIterable, Sendable {
    /// ふだんは隠し、ポインタを Web 表示の上端に寄せたときだけ重ねて出す（Roa と同じ）
    case hover
    /// Web 表示の上に薄いバーを常に出す（Arc と同じ）
    case toolbar
}

/// 付録 A
enum SearchEngine: String, Codable, CaseIterable, Sendable {
    case google, duckDuckGo, bing, perplexity, kagi, claude
}

// MARK: - URL の読み方

// URL が 1 つ読めないだけで state.json 全体が読めなくならないよう、読めない URL は代わりのものにする
// （空の URL などは書けても読めない）。書き方は変えない

extension KeyedDecodingContainer {
    /// URL として読めなければ、文字列から作り直す。それもできなければ nil
    func lenientURL(forKey key: Key) -> URL? {
        if let url = try? decodeIfPresent(URL.self, forKey: key) { return url }
        return (try? decodeIfPresent(String.self, forKey: key)).flatMap { $0.flatMap(URL.init(string:)) }
    }
}

extension URL {
    /// state.json に書いて読み戻せる URL。読み戻せないもの（空の URL など）は about:blank にする
    var storable: URL {
        URL(string: absoluteString) != nil ? self : URL(string: "about:blank")!
    }
}

extension Tab {
    private enum CodingKeys: String, CodingKey { case id, url, title, customTitle, savedURL, lastActiveAt }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        savedURL = c.lenientURL(forKey: .savedURL)
        url = c.lenientURL(forKey: .url) ?? savedURL ?? URL(string: "about:blank")!
        title = try c.decode(String.self, forKey: .title)
        customTitle = try c.decodeIfPresent(String.self, forKey: .customTitle)
        lastActiveAt = try c.decode(Date.self, forKey: .lastActiveAt)
    }
}

extension ArchivedTab {
    private enum CodingKeys: String, CodingKey { case url, title, spaceID, archivedAt, closedByUser }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        url = c.lenientURL(forKey: .url) ?? URL(string: "about:blank")!
        title = try c.decode(String.self, forKey: .title)
        spaceID = try c.decode(UUID.self, forKey: .spaceID)
        archivedAt = try c.decode(Date.self, forKey: .archivedAt)
        closedByUser = try c.decode(Bool.self, forKey: .closedByUser)
    }
}

// MARK: - Node の保存形式

// `{"tab": {...}}` か `{"folder": {...}}` の形で書く
extension Node: Codable {
    private enum CodingKeys: String, CodingKey { case tab, folder }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let tab = try container.decodeIfPresent(Tab.self, forKey: .tab) {
            self = .tab(tab)
        } else if let folder = try container.decodeIfPresent(Folder.self, forKey: .folder) {
            self = .folder(folder)
        } else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Node は tab か folder のどちらかを持つ"))
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .tab(let tab): try container.encode(tab, forKey: .tab)
        case .folder(let folder): try container.encode(folder, forKey: .folder)
        }
    }
}

// MARK: - 初期状態と修復

extension BrowserState {
    /// 初回起動時の状態：プロファイル「既定」と Space 1 つ（9.2）
    static func initial() -> BrowserState {
        let profile = Profile(id: UUID(), name: "既定", dataStoreID: UUID(), favorites: [])
        let space = Space(id: UUID(), name: "ホーム", color: SpaceColor.swatches[0], profileID: profile.id, pinned: [], tabs: [], selectedTabID: nil, split: nil)
        return BrowserState(
            formatVersion: currentFormatVersion,
            profiles: [profile],
            spaces: [space],
            activeSpaceID: space.id,
            archive: [],
            permissions: [],
            blockerExceptions: [],
            pendingStoreRemovals: [],
            settings: .default
        )
    }

    /// 読み込み時に 1 回行う修復（7.1）
    func repaired() -> BrowserState {
        var state = self
        if state.profiles.isEmpty {
            state.profiles = [Profile(id: UUID(), name: "既定", dataStoreID: UUID(), favorites: [])]
        }
        let firstProfileID = state.profiles[0].id
        if state.spaces.isEmpty {
            state.spaces = [Space(id: UUID(), name: "ホーム", color: SpaceColor.swatches[0], profileID: firstProfileID, pinned: [], tabs: [], selectedTabID: nil, split: nil)]
        }
        // 拡大率：数でない値・範囲の外・100% は捨てる。空になったら持たない
        for index in state.profiles.indices {
            guard let zoom = state.profiles[index].zoom else { continue }
            let kept = zoom.filter { SiteZoom.isValid($0.value) && !SiteZoom.isDefault($0.value) && !$0.key.isEmpty }
            state.profiles[index].zoom = kept.isEmpty ? nil : kept
        }
        let profileIDs = Set(state.profiles.map(\.id))
        for index in state.spaces.indices {
            if !profileIDs.contains(state.spaces[index].profileID) {
                state.spaces[index].profileID = firstProfileID
            }
            state.spaces[index].color = SpaceColor.migrated(state.spaces[index].color)
            if state.spaces[index].pinned.folderDepth > Folder.maxDepth {
                state.spaces[index].pinned = state.spaces[index].pinned.limitingFolderDepth()
            }
            let reachable = state.reachableTabIDs(in: state.spaces[index])
            if let selected = state.spaces[index].selectedTabID, !reachable.contains(selected) {
                state.spaces[index].selectedTabID = nil
            }
            // 数でない値（NaN・無限大）は既定に戻す
            if let ratio = state.spaces[index].split?.ratio, !ratio.isFinite { state.spaces[index].split?.ratio = 0.5 }
            if let theme = state.spaces[index].theme, !theme.grain.isFinite || !theme.intensity.isFinite {
                state.spaces[index].theme = theme.sanitized
            }
            if let split = state.spaces[index].split,
               split.leftTabID == split.rightTabID || !reachable.contains(split.leftTabID) || !reachable.contains(split.rightTabID) {
                state.spaces[index].split = nil
            }
        }
        if !state.settings.sidebarWidth.isFinite { state.settings.sidebarWidth = Settings.default.sidebarWidth }
        if !state.spaces.contains(where: { $0.id == state.activeSpaceID }) {
            state.activeSpaceID = state.spaces[0].id
        }
        return state
    }

    /// その Space から選べるタブ：ピン留め（フォルダの中を含む）、タブ、その Space のプロファイルのお気に入り
    func reachableTabIDs(in space: Space) -> Set<UUID> {
        var ids = Set(space.tabs.map(\.id))
        ids.formUnion(space.pinned.flatMap(\.allTabs).map(\.id))
        if let profile = profiles.first(where: { $0.id == space.profileID }) {
            ids.formUnion(profile.favorites.map(\.id))
        }
        return ids
    }
}

extension Node {
    /// この項目とフォルダの中にあるタブ（入れ子を含む、並び順）
    var allTabs: [Tab] {
        switch self {
        case .tab(let tab): [tab]
        case .folder(let folder): folder.children.flatMap(\.allTabs)
        }
    }
}

/// Space の色の見本（9.2 の 8 色）。配色は未決（16 章）のため仮の値
enum SpaceColor {
    static let swatches = ["#a493e0", "#9db4f0", "#8ecfd0", "#a3d39c", "#f0d27a", "#f2b183", "#eea6c2", "#c9c9cc"]
    /// 最初の版の仮の色。読み込むときに、同じ位置の今の色へ置き換える
    static let legacy = ["#7A8AA6", "#C26B6B", "#C9935A", "#B8A94E", "#6E9E6E", "#5A9BA8", "#8A74B8", "#B5739A"]

    static func migrated(_ hex: String) -> String {
        guard let i = legacy.firstIndex(where: { $0.caseInsensitiveCompare(hex) == .orderedSame }) else { return hex }
        return swatches[i]
    }
}

// MARK: - プロファイルの読み方（同じファイルに置く。Codable の合成と組み合わせるため）

extension Profile {
    private enum CodingKeys: String, CodingKey { case id, name, dataStoreID, favorites, zoom }

    /// 拡大率が読めなくても、プロファイル（と state.json 全体）は読めるようにする。読めない値の項目だけを捨てる
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        dataStoreID = try c.decode(UUID.self, forKey: .dataStoreID)
        favorites = try c.decode([Tab].self, forKey: .favorites)
        if let strict = try? c.decodeIfPresent([String: Double].self, forKey: .zoom) {
            zoom = strict
        } else if let loose = try? c.decodeIfPresent([String: LooseNumber].self, forKey: .zoom) {
            let kept = loose.compactMapValues(\.value)
            zoom = kept.isEmpty ? nil : kept
        } else {
            zoom = nil
        }
    }
}

/// 数として読めれば数、読めなければ nil（拡大率の一覧の中の、壊れた 1 項目だけを捨てるため）
private struct LooseNumber: Decodable {
    let value: Double?
    init(from decoder: any Decoder) throws {
        value = try? decoder.singleValueContainer().decode(Double.self)
    }
}
