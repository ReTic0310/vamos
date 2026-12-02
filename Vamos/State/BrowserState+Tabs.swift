import Foundation

/// タブがサイドバーのどの区分にあるか
enum TabPlace: Equatable, Sendable {
    /// お気に入り（プロファイルに属する）
    case favorite(profileID: UUID)
    /// ピン留め（フォルダの中を含む）
    case pinned(spaceID: UUID)
    /// タブ
    case tab(spaceID: UUID)

    /// お気に入りとピン留めは `savedURL` を持ち、⌘W で閉じずにアンロードする
    var isSaved: Bool {
        if case .tab = self { false } else { true }
    }
}

extension BrowserState {
    func space(_ id: UUID) -> Space? {
        spaces.first { $0.id == id }
    }

    func profile(_ id: UUID) -> Profile? {
        profiles.first { $0.id == id }
    }

    func tab(_ id: UUID) -> Tab? {
        for profile in profiles {
            if let tab = profile.favorites.first(where: { $0.id == id }) { return tab }
        }
        for space in spaces {
            if let tab = space.tabs.first(where: { $0.id == id }) { return tab }
            if let tab = space.pinned.flatMap(\.allTabs).first(where: { $0.id == id }) { return tab }
        }
        return nil
    }

    func place(of id: UUID) -> TabPlace? {
        for profile in profiles where profile.favorites.contains(where: { $0.id == id }) {
            return .favorite(profileID: profile.id)
        }
        for space in spaces {
            if space.tabs.contains(where: { $0.id == id }) { return .tab(spaceID: space.id) }
            if space.pinned.flatMap(\.allTabs).contains(where: { $0.id == id }) { return .pinned(spaceID: space.id) }
        }
        return nil
    }

    /// タブを使うプロファイル。お気に入りはそのプロファイル、ほかは Space のプロファイル
    func profileID(ofTab id: UUID) -> UUID? {
        switch place(of: id) {
        case .favorite(let profileID): profileID
        case .pinned(let spaceID), .tab(let spaceID): space(spaceID)?.profileID
        case nil: nil
        }
    }

    /// どこにあるタブでも、その場で書き換える
    @discardableResult
    mutating func updateTab(_ id: UUID, _ body: (inout Tab) -> Void) -> Bool {
        for p in profiles.indices {
            if let i = profiles[p].favorites.firstIndex(where: { $0.id == id }) {
                body(&profiles[p].favorites[i])
                return true
            }
        }
        for s in spaces.indices {
            if let i = spaces[s].tabs.firstIndex(where: { $0.id == id }) {
                body(&spaces[s].tabs[i])
                return true
            }
            if spaces[s].pinned.updateTab(id, body) { return true }
        }
        return false
    }

    /// サイドバーの上から数えた並び：お気に入り、ピン留め、タブ。閉じたフォルダの中は数えない（8.2）
    func sidebarOrder(spaceID: UUID) -> [UUID] {
        guard let space = space(spaceID) else { return [] }
        let favorites = profile(space.profileID)?.favorites.map(\.id) ?? []
        return favorites + space.pinned.flatMap(\.visibleTabIDs) + space.tabs.map(\.id)
    }
}

extension Node {
    /// 開いているフォルダの中だけをたどる
    var visibleTabIDs: [UUID] {
        switch self {
        case .tab(let tab): [tab.id]
        case .folder(let folder): folder.isOpen ? folder.children.flatMap(\.visibleTabIDs) : []
        }
    }
}

extension Array where Element == Node {
    @discardableResult
    mutating func updateTab(_ id: UUID, _ body: (inout Tab) -> Void) -> Bool {
        for i in indices {
            switch self[i] {
            case .tab(var tab) where tab.id == id:
                body(&tab)
                self[i] = .tab(tab)
                return true
            case .folder(var folder):
                if folder.children.updateTab(id, body) {
                    self[i] = .folder(folder)
                    return true
                }
            default:
                break
            }
        }
        return false
    }
}
