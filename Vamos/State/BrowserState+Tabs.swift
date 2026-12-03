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

// MARK: - 木の操作（ピン留めとフォルダ）

extension Array where Element == Node {
    /// どの深さにあっても取り除いて返す
    mutating func removeNode(_ id: UUID) -> Node? {
        if let i = firstIndex(where: { $0.id == id }) {
            return remove(at: i)
        }
        for i in indices {
            guard case .folder(var folder) = self[i] else { continue }
            if let node = folder.children.removeNode(id) {
                self[i] = .folder(folder)
                return node
            }
        }
        return nil
    }

    /// `parent` が nil なら一番上の階層。`index` は範囲に丸める
    @discardableResult
    mutating func insertNode(_ node: Node, parent: UUID?, at index: Int) -> Bool {
        guard let parent else {
            insert(node, at: Swift.max(0, Swift.min(index, count)))
            return true
        }
        for i in indices {
            guard case .folder(var folder) = self[i] else { continue }
            if folder.id == parent {
                folder.children.insert(node, at: Swift.max(0, Swift.min(index, folder.children.count)))
                self[i] = .folder(folder)
                return true
            }
            if folder.children.insertNode(node, parent: parent, at: index) {
                self[i] = .folder(folder)
                return true
            }
        }
        return false
    }

    @discardableResult
    mutating func updateFolder(_ id: UUID, _ body: (inout Folder) -> Void) -> Bool {
        for i in indices {
            guard case .folder(var folder) = self[i] else { continue }
            if folder.id == id {
                body(&folder)
                self[i] = .folder(folder)
                return true
            }
            if folder.children.updateFolder(id, body) {
                self[i] = .folder(folder)
                return true
            }
        }
        return false
    }

    /// フォルダを消し、中身をその場所（1 つ上の階層）へ出す
    @discardableResult
    mutating func dissolveFolder(_ id: UUID) -> Bool {
        if let i = firstIndex(where: { $0.id == id }), case .folder(let folder) = self[i] {
            replaceSubrange(i...i, with: folder.children)
            return true
        }
        for i in indices {
            guard case .folder(var folder) = self[i] else { continue }
            if folder.children.dissolveFolder(id) {
                self[i] = .folder(folder)
                return true
            }
        }
        return false
    }

    func folder(_ id: UUID) -> Folder? {
        for node in self {
            guard case .folder(let folder) = node else { continue }
            if folder.id == id { return folder }
            if let found = folder.children.folder(id) { return found }
        }
        return nil
    }

    /// `id` を中に含むか（フォルダを自分の中へ入れないための確認）
    func contains(id: UUID) -> Bool {
        contains { node in
            if node.id == id { return true }
            if case .folder(let folder) = node { return folder.children.contains(id: id) }
            return false
        }
    }
}

// MARK: - フォルダの入れ子の上限

extension Folder {
    /// 入れ子にできる段数。これより深いと JSON の入れ子の上限（512）に近づき、保存も読み込みもできなくなる。
    /// Arc の取り込み（30 段）より少し深くまで許す
    static let maxDepth = 32
}

extension Array where Element == Node {
    /// フォルダの段数（フォルダがなければ 0）
    var folderDepth: Int {
        reduce(0) { depth, node in
            guard case .folder(let folder) = node else { return depth }
            return Swift.max(depth, 1 + folder.children.folderDepth)
        }
    }

    /// そのフォルダが何段目か（一番上の階層のフォルダが 1）。なければ nil
    func folderLevel(of id: UUID, level: Int = 1) -> Int? {
        for node in self {
            guard case .folder(let folder) = node else { continue }
            if folder.id == id { return level }
            if let found = folder.children.folderLevel(of: id, level: level + 1) { return found }
        }
        return nil
    }

    /// そのフォルダを直接含むフォルダ。一番上の階層なら nil
    func parentFolder(of id: UUID, parent: UUID? = nil) -> UUID? {
        for node in self {
            guard case .folder(let folder) = node else { continue }
            if folder.id == id { return parent }
            if folder.children.contains(id: id) { return folder.children.parentFolder(of: id, parent: folder.id) }
        }
        return nil
    }

    /// 上限より深いフォルダをほどき、中身を 1 つ上の階層へ出す（中身は失わない）
    func limitingFolderDepth(level: Int = 1) -> [Node] {
        flatMap { node -> [Node] in
            guard case .folder(var folder) = node else { return [node] }
            if level > Folder.maxDepth { return folder.children.limitingFolderDepth(level: level) }
            folder.children = folder.children.limitingFolderDepth(level: level + 1)
            return [.folder(folder)]
        }
    }
}
