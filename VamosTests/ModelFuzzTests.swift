import Foundation
import Testing
@testable import Vamos

// 状態の操作のファズ（13 章、N-14）。決まった種から操作の列を作って Browser に当て、
// 操作のたびに不変条件と「利用者の中身が黙って消えない」ことを確かめる。
// 既定の回数は短く保つ。多く回すときは `TEST_RUNNER_VAMOS_FUZZ_SEQUENCES=5000` を付けて xcodebuild を呼ぶ

/// 決まった種から同じ列を出す乱数（SplitMix64）
struct SeededRandom: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// ファズで使う、癖のある名前と URL
enum FuzzData {
    static let names = ["", " ", "仕事", "👨‍👩‍👧‍👦🏳️‍🌈", "مرحبا بالعالم", "a\u{0}b", "\u{202E}gnp.exe", "\n\t", String(repeating: "長", count: 300), "\"'\\/<>&", "Ｚ̤͔ͧ̑̓ä͖̭̈̇lͮ̒ͫǫ̗"]
    static let urls: [URL] = [
        "https://example.com/", "about:blank", "data:text/html,%3Cp%3Ehi", "https://xn--r8jz45g.jp/%E3%83%91%E3%82%B9?q=%E6%97%A5",
        "file:///tmp/a%20b", "https://a.example/#frag", "blob:https://a.example/123", "javascript:void(0)",
        "https://user:pass@host.example:8080/p?a=1&b=2", "http://[::1]:3000/", "https://example.com/" + String(repeating: "x", count: 2000),
        "vamos://internal", "https://example.com/?q=%00%FF",
    ].compactMap(URL.init(string:)) + [URLComponents().url].compactMap { $0 } // 空の URL（書けても読めなかった）

    static func name(_ rng: inout SeededRandom) -> String { names.randomElement(using: &rng)! }
    static func url(_ rng: inout SeededRandom) -> URL { urls.randomElement(using: &rng)! }
}

/// 状態の上の 1 つの操作。対象は「何番目か」で持ち、当てるときに今の状態から選ぶ（列を縮めても意味が保たれる）
enum FuzzOp: CustomStringConvertible {
    case open(select: Bool, opener: Int?, url: Int)
    case select(Int)
    case close(Int)
    case closeSelected
    case clear
    case moveTab(Int, dest: Int, target: Int, index: Int)
    case moveFolder(Int, dest: Int, target: Int, index: Int)
    case togglePin(Int)
    case rename(Int, String)
    case deleteItem(Int)
    case createFolder(parent: Int?)
    case setFolderOpen(Int, Bool)
    case deleteFolder(Int)
    case split(Int, Int)
    case splitWithPrevious
    case unsplit
    case ratio(Double)
    case createSpace(profile: Int)
    case deleteSpace(Int)
    case switchSpace(Int)
    case moveSpace(Int, Int)
    case setSpaceProfile(Int, Int)
    case createProfile(String)
    case deleteProfile(Int)
    case archiveStale(hours: Int)
    case reopen
    case restore(Int)
    case deleteArchived(Int)
    case importArc(ArcImport.Result)
    case commit(Int, url: Int)
    case title(Int, String)
    case saveCurrentURL(Int)
    case returnToSaved(Int)
    case relaunch
    /// 今ある一番深いフォルダの中へ、さらにフォルダを重ねる
    case deepFolders(Int)
    /// 数でない値（NaN・無限大）の配色と分割
    case oddNumbers(Double)
    /// ウィンドウ（9.16）：開く、閉じる（最後の 1 つも）、前に出す、写しを押して本物を移す
    case openWindow
    case closeWindow(Int)
    case focusWindow(Int)
    case claim(Int)

    var description: String {
        switch self {
        case .importArc(let r): "importArc(spaces: \(r.spaces.count), pinned: \(r.pinnedCount), favorites: \(r.favoriteCount))"
        default:
            // 自分の description を呼ばないよう、Mirror で名前と値を出す
            Mirror(reflecting: self).children.first.map { "\($0.label ?? "?")\($0.value)" } ?? "\(Mirror(reflecting: self).subjectType)"
        }
    }

    static func random(_ rng: inout SeededRandom) -> FuzzOp {
        func n() -> Int { Int.random(in: 0..<64, using: &rng) }
        switch Int.random(in: 0..<112, using: &rng) {
        case 0..<14: return .open(select: Bool.random(using: &rng), opener: Bool.random(using: &rng) ? n() : nil, url: n())
        case 14..<20: return .select(n())
        case 20..<26: return .close(n())
        case 26..<28: return .closeSelected
        case 28..<29: return .clear
        case 29..<39: return .moveTab(n(), dest: n(), target: n(), index: Int.random(in: -2...12, using: &rng))
        case 39..<44: return .moveFolder(n(), dest: n(), target: n(), index: Int.random(in: -2...12, using: &rng))
        case 44..<48: return .togglePin(n())
        case 48..<50: return .rename(n(), FuzzData.name(&rng))
        case 50..<53: return .deleteItem(n())
        case 53..<58: return .createFolder(parent: Bool.random(using: &rng) ? n() : nil)
        case 58..<59: return .setFolderOpen(n(), Bool.random(using: &rng))
        case 59..<61: return .deleteFolder(n())
        case 61..<64: return .split(n(), n())
        case 64..<65: return .splitWithPrevious
        case 65..<66: return .unsplit
        case 66..<67: return .ratio(Double.random(in: -1...2, using: &rng))
        case 67..<69: return .createSpace(profile: n())
        case 69..<70: return .deleteSpace(n())
        case 70..<73: return .switchSpace(n())
        case 73..<74: return .moveSpace(n(), Int.random(in: -1...8, using: &rng))
        case 74..<75: return .setSpaceProfile(n(), n())
        case 75..<76: return .createProfile(FuzzData.name(&rng))
        case 76..<77: return .deleteProfile(n())
        case 77..<79: return .archiveStale(hours: Int.random(in: 0...48, using: &rng))
        case 79..<82: return .reopen
        case 82..<84: return .restore(n())
        case 84..<85: return .deleteArchived(n())
        case 85..<87: return .importArc(randomArc(&rng))
        case 87..<91: return .commit(n(), url: n())
        case 91..<94: return .title(n(), FuzzData.name(&rng))
        case 94..<95: return .saveCurrentURL(n())
        case 95..<96: return .returnToSaved(n())
        case 96..<97: return .deepFolders(Int.random(in: 1...60, using: &rng))
        case 97..<98: return .oddNumbers([Double.nan, .infinity, -.infinity, 1e308, -0.0].randomElement(using: &rng)!)
        case 100..<104: return .openWindow
        case 104..<106: return .closeWindow(n())
        case 106..<110: return .focusWindow(n())
        case 110..<112: return .claim(n())
        default: return .relaunch
        }
    }

    /// でたらめな Arc の取り込み結果（入れ子のフォルダ、同じ URL、空の名前、プロファイル名の重なりを含む）
    static func randomArc(_ rng: inout SeededRandom) -> ArcImport.Result {
        func items(_ depth: Int) -> [ArcImport.Item] {
            (0..<Int.random(in: 0...4, using: &rng)).map { _ in
                if depth < 6, Int.random(in: 0..<4, using: &rng) == 0 {
                    return ArcImport.Item(kind: .folder(name: FuzzData.name(&rng), children: items(depth + 1)))
                }
                return ArcImport.Item(kind: .tab(url: FuzzData.url(&rng), title: FuzzData.name(&rng), customTitle: Bool.random(using: &rng) ? FuzzData.name(&rng) : nil))
            }
        }
        let profiles: [String?] = [nil, "既定", "Profile 1", "", "👻"]
        let spaces = (0..<Int.random(in: 0...3, using: &rng)).map { _ in
            ArcImport.ImportedSpace(name: FuzzData.name(&rng), color: SpaceColor.swatches.randomElement(using: &rng)!, profile: profiles.randomElement(using: &rng)!, pinned: items(0))
        }
        var favorites: [String?: [ArcImport.Item]] = [:]
        for _ in 0..<Int.random(in: 0...2, using: &rng) {
            favorites[profiles.randomElement(using: &rng)!, default: []] += items(6)
        }
        return ArcImport.Result(spaces: spaces, favorites: favorites)
    }
}

/// 状態を外から見るための道具
extension BrowserState {
    /// すべてのタブ（重なりも数える）
    var fuzzAllTabs: [Tab] {
        profiles.flatMap(\.favorites) + spaces.flatMap { $0.pinned.flatMap(\.allTabs) + $0.tabs }
    }

    var fuzzAllFolders: [Folder] { spaces.flatMap { FuzzOp.folders($0.pinned) } }

    /// その Space から選べるタブを決まった順で（Set は順が定まらないため）
    func fuzzReachable(_ space: Space) -> [UUID] {
        (profile(space.profileID)?.favorites.map(\.id) ?? []) + space.pinned.flatMap(\.allTabs).map(\.id) + space.tabs.map(\.id)
    }
}

extension FuzzOp {
    static func folders(_ nodes: [Node]) -> [Folder] {
        nodes.flatMap { node -> [Folder] in
            if case .folder(let f) = node { return [f] + folders(f.children) }
            return []
        }
    }

    static func depth(_ nodes: [Node]) -> Int {
        nodes.map { node in
            if case .folder(let f) = node { return 1 + depth(f.children) }
            return 0
        }.max() ?? 0
    }
}

/// 1 回の操作で許される変化
struct FuzzExpectation {
    /// 消えてよいタブ（明示の削除・閉じる・アーカイブ）
    var removableTabs: Set<UUID> = []
    /// 消えたらアーカイブに入っていなければならないタブ
    var archivedTabs: Set<UUID> = []
    var removableFolders: Set<UUID> = []
    /// アーカイブから明示に外してよい件数
    var archiveRemovals = 0
    /// 増えるタブの数（nil は確かめない）
    var addedTabs: ClosedRange<Int>? = 0...0
}

@MainActor
final class FuzzRunner {
    var browser: Browser
    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private(set) var violations: [String] = []

    init() {
        browser = Browser(state: .initial())
        attachClock()
    }

    private func attachClock() {
        browser.now = { [unowned self] in self.clock }
    }

    private func pick<T>(_ array: [T], _ n: Int) -> T? {
        array.isEmpty ? nil : array[((n % array.count) + array.count) % array.count]
    }

    private var state: BrowserState { browser.state }
    private var activeReachable: [UUID] { state.fuzzReachable(browser.activeSpace) }
    private var activeFolders: [UUID] { FuzzOp.folders(browser.activeSpace.pinned).map(\.id) }

    /// 操作を当て、許される変化を返す
    func apply(_ op: FuzzOp) -> FuzzExpectation {
        clock.addTimeInterval(1)
        var e = FuzzExpectation()
        switch op {
        case .open(let select, let opener, let url):
            let origin: Browser.Origin = opener.flatMap { pick(activeReachable, $0) }.map { .page(opener: $0) } ?? .user
            browser.openTab(url: pick(FuzzData.urls, url)!, origin: origin, select: select)
            e.addedTabs = 1...1
        case .select(let n):
            if let id = pick(activeReachable, n) { browser.selectTab(id) }
        case .close(let n):
            guard let id = pick(activeReachable, n) else { break }
            if case .tab? = state.place(of: id) { e.removableTabs = [id]; e.archivedTabs = [id] }
            browser.closeTab(id)
        case .closeSelected:
            if let id = browser.selectedTabID, case .tab? = state.place(of: id) { e.removableTabs = [id]; e.archivedTabs = [id] }
            browser.closeSelectedTab()
        case .clear:
            e.removableTabs = Set(browser.activeSpace.tabs.map(\.id))
            e.archivedTabs = e.removableTabs
            browser.clearTabs()
        case .moveTab(let n, let dest, let target, let index):
            guard let id = pick(activeReachable, n) else { break }
            browser.move(id, to: destination(dest, target: target, index: index))
        case .moveFolder(let n, let dest, let target, let index):
            guard let id = pick(activeFolders, n) else { break }
            browser.move(id, to: destination(dest, target: target, index: index))
        case .togglePin(let n):
            if let id = pick(activeReachable, n) { browser.togglePin(id) }
        case .rename(let n, let name):
            if let id = pick(activeReachable + activeFolders, n) { browser.rename(id, to: name) }
        case .deleteItem(let n):
            guard let id = pick(activeReachable, n) else { break }
            e.removableTabs = [id]
            browser.deleteItem(id)
        case .createFolder(let parent):
            browser.createFolder(name: "F", parent: parent.flatMap { pick(activeFolders, $0) })
        case .setFolderOpen(let n, let open):
            if let id = pick(activeFolders, n) { browser.setFolderOpen(id, open) }
        case .deleteFolder(let n):
            guard let id = pick(activeFolders, n) else { break }
            e.removableFolders = [id]
            browser.deleteFolder(id)
        case .split(let a, let b):
            if let l = pick(activeReachable, a), let r = pick(activeReachable, b) { browser.makeSplit(left: l, right: r) }
        case .splitWithPrevious:
            browser.splitWithPrevious()
        case .unsplit:
            browser.unsplit()
        case .ratio(let r):
            browser.setSplitRatio(r)
        case .createSpace(let p):
            browser.createSpace(name: "S", color: SpaceColor.swatches[0], profileID: pick(state.profiles, p)!.id)
        case .deleteSpace(let n):
            let space = pick(state.spaces, n)!
            if state.spaces.count > 1 {
                e.removableTabs = Set(space.pinned.flatMap(\.allTabs).map(\.id) + space.tabs.map(\.id))
                e.removableFolders = Set(FuzzOp.folders(space.pinned).map(\.id))
            }
            browser.deleteSpace(space.id)
        case .switchSpace(let n):
            browser.switchSpace(pick(state.spaces, n)!.id)
        case .moveSpace(let n, let index):
            browser.moveSpace(pick(state.spaces, n)!.id, to: index)
        case .setSpaceProfile(let s, let p):
            browser.updateSpace(pick(state.spaces, s)!.id, profileID: pick(state.profiles, p)!.id)
        case .createProfile(let name):
            browser.createProfile(name: name)
        case .deleteProfile(let n):
            let profile = pick(state.profiles, n)!
            if browser.canDeleteProfile(profile.id) {
                e.removableTabs = Set(profile.favorites.map(\.id))
                // そのプロファイルで閉じたタブ（とどのプロファイルのものか分からないもの）も消す（7.4）
                e.archiveRemovals = state.archive.count { [nil, profile.id].contains(state.profileID(ofArchived: $0)) }
            }
            browser.deleteProfile(profile.id)
        case .archiveStale(let hours):
            clock.addTimeInterval(Double(hours) * 3600)
            let moved = Set(state.spaces.flatMap(\.tabs).map(\.id))
            e.removableTabs = moved
            e.archivedTabs = moved
            browser.archiveStaleTabs()
        case .reopen:
            if browser.canReopenClosedTab { e.archiveRemovals = 1; e.addedTabs = 1...1 }
            browser.reopenClosedTab()
        case .restore(let n):
            guard let entry = pick(state.archive, n) else { break }
            e.archiveRemovals = 1
            e.addedTabs = 1...1
            browser.restoreArchived(entry)
        case .deleteArchived(let n):
            guard let entry = pick(state.archive, n) else { break }
            e.archiveRemovals = 1
            browser.deleteArchived(entry)
        case .importArc(let result):
            let pinned = result.pinnedCount
            e.addedTabs = pinned...(pinned + result.favoriteCount)
            browser.importArc(result)
        case .commit(let n, let url):
            if let id = pick(activeReachable, n) { browser.pageCommitted(id, url: pick(FuzzData.urls, url)!) }
        case .title(let n, let title):
            if let id = pick(activeReachable, n) { browser.pageTitleChanged(id, title: title) }
        case .saveCurrentURL(let n):
            if let id = pick(activeReachable, n) { browser.saveCurrentURL(id) }
        case .returnToSaved(let n):
            if let id = pick(activeReachable, n) { browser.returnToSaved(id) }
        case .deepFolders(let count):
            for _ in 0..<count {
                let deepest = FuzzOp.folders(browser.activeSpace.pinned).max { (browser.activeSpace.pinned.folderLevel(of: $0.id) ?? 0) < (browser.activeSpace.pinned.folderLevel(of: $1.id) ?? 0) }
                browser.createFolder(name: "深", parent: deepest?.id)
            }
        case .oddNumbers(let x):
            browser.updateSpace(browser.activeSpace.id, theme: SpaceTheme(mode: .dark, extra: [], grain: x, intensity: x))
            browser.setSplitRatio(x)
            browser.setSidebarWidth(x)
        case .openWindow:
            if state.windows.count < 4 { browser.openWindow() }
        case .closeWindow(let n):
            if let window = pick(state.windows, n) { browser.closeWindow(window.id) }
            // 1 つもなくなったら、Dock から開き直す
            if state.windows.isEmpty, n % 2 == 0 { browser.openWindow() }
        case .focusWindow(let n):
            if let window = pick(state.windows, n) { browser.focusWindow(window.id) }
        case .claim(let n):
            if let window = pick(state.windows, n), let tab = browser.wantedTabs(in: window.id).first { browser.claim(tab, in: window.id) }
        case .relaunch:
            // 保存して読み直す（異常終了のあとの起動と同じ）
            let data = try! StateCoding.encoder().encode(state)
            let decoded = try! StateMigration.decode(data) { _ in }
            browser = Browser(state: decoded.repaired())
            attachClock()
        }
        return e
    }

    private func destination(_ dest: Int, target: Int, index: Int) -> Browser.Destination {
        switch dest % 4 {
        case 0: .favorites(index: index)
        case 1: .pinned(parent: target % 3 == 0 ? nil : pick(activeFolders, target), index: index)
        case 2: .tabs(index: index)
        default: .space(pick(state.spaces, target)!.id)
        }
    }

    /// 操作のあとに成り立つべきこと。破れたら説明を返す
    func check(before: BrowserState, expectation e: FuzzExpectation, archiveLimit: Date) -> [String] {
        var problems: [String] = []
        let after = state
        if after != after.repaired() { problems.append("修復で変わる（行き先のない参照、深すぎるフォルダ、数でない値）") }
        // ウィンドウ（9.16）
        if let focused = after.focusedWindowID, !after.windows.contains(where: { $0.id == focused }) { problems.append("今のウィンドウが一覧にない") }
        if Set(after.windows.map(\.id)).count != after.windows.count { problems.append("同じウィンドウが 2 つある") }
        for window in after.syncedWindows where window != window.normalized(in: after) { problems.append("ウィンドウの見え方が共通の状態と合わない") }
        // 選ばれているタブには、本物の Web 表示を持つウィンドウがちょうど 1 つある（描くたびに問う順で確かめる）
        let wanting = Dictionary(grouping: after.windows.flatMap { w in browser.wantedTabs(in: w.id).map { ($0, w.id) } }, by: \.0)
        for (tab, pairs) in wanting {
            let holders = pairs.filter { browser.shows(tab, in: $0.1) }.count
            if holders != 1 { problems.append("本物を持つウィンドウが \(holders) 個") }
            if pairs.filter({ browser.shows(tab, in: $0.1) }).count != 1 { problems.append("もう一度問うと本物を持つウィンドウが変わる") }
        }
        if after.spaces.contains(where: { $0.pinned.folderDepth > Folder.maxDepth }) { problems.append("フォルダが深すぎる") }

        let tabs = after.fuzzAllTabs.map(\.id)
        if Set(tabs).count != tabs.count { problems.append("同じタブが 2 か所にある") }
        let folders = after.fuzzAllFolders.map(\.id)
        if Set(folders).count != folders.count { problems.append("同じフォルダが 2 か所にある") }
        if !Set(folders).isDisjoint(with: tabs) { problems.append("フォルダとタブの ID が重なる") }

        let beforeTabs = Set(before.fuzzAllTabs.map(\.id)), afterTabs = Set(tabs)
        let removed = beforeTabs.subtracting(afterTabs)
        if !removed.isSubset(of: e.removableTabs) { problems.append("タブが黙って消えた：\(removed.subtracting(e.removableTabs).count) 件") }
        let added = afterTabs.subtracting(beforeTabs).count
        if let range = e.addedTabs, !range.contains(added) { problems.append("増えたタブの数が違う：\(added)（期待 \(range)）") }
        // 閉じた・アーカイブしたタブは、アーカイブに入っている（上限と 30 日で外れたものを除く）
        let archivedCount = removed.intersection(e.archivedTabs).count
        let newEntries = after.archive.filter { entry in !before.archive.contains(entry) }.count
        if newEntries < archivedCount, after.archive.count < 1000 { problems.append("閉じたタブがアーカイブに入っていない") }
        let lostEntries = before.archive.filter { entry in !after.archive.contains(entry) && entry.archivedAt >= archiveLimit }.count
        if lostEntries > e.archiveRemovals, after.archive.count < 1000 { problems.append("アーカイブが黙って消えた：\(lostEntries - e.archiveRemovals) 件") }

        let removedFolders = Set(before.fuzzAllFolders.map(\.id)).subtracting(folders)
        if !removedFolders.isSubset(of: e.removableFolders) { problems.append("フォルダが黙って消えた") }

        // 保存して読み直すと一致する
        do {
            let data = try StateCoding.encoder().encode(after)
            let decoded = try StateMigration.decode(data) { _ in }
            if decoded != after { problems.append("保存して読み直すと変わる") }
        } catch {
            problems.append("保存して読み直せない：\(error)")
        }
        // アーカイブの項目はどれも戻せる
        if let entry = after.archive.last {
            let copy = Browser(state: after)
            if copy.restoreArchived(entry) == nil { problems.append("アーカイブから戻せない") }
        }
        return problems
    }

    /// 列を流す。破れたら (何番目, 説明) を返す
    func run(_ ops: [FuzzOp]) -> (Int, [String])? {
        for (i, op) in ops.enumerated() {
            let before = state
            let e = apply(op)
            let problems = check(before: before, expectation: e, archiveLimit: clock.addingTimeInterval(-Browser.archiveDays * 86_400))
            if !problems.isEmpty { return (i, problems) }
        }
        return nil
    }
}

extension HeavyDataTests {
    @MainActor
    struct ModelFuzzTests {
        static var sequences: Int {
            Int(ProcessInfo.processInfo.environment["VAMOS_FUZZ_SEQUENCES"] ?? "") ?? 300
        }
        static var opsPerSequence: Int {
            Int(ProcessInfo.processInfo.environment["VAMOS_FUZZ_OPS"] ?? "") ?? 80
        }

        /// 集めた数を、一時フォルダの vamos-fuzz-stats.txt に足す（多く回したときの記録）
        static func report(_ line: String) {
            let url = FileManager.default.temporaryDirectory.appending(path: "vamos-fuzz-stats.txt")
            let data = Data((line + "\n").utf8)
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            } else {
                try? data.write(to: url)
            }
        }

        /// 破れた列を、破れたまま短くする（1 つずつ外してみる）
        static func minimize(_ ops: [FuzzOp]) -> [FuzzOp] {
            var ops = ops
            var i = 0
            while i < ops.count {
                var candidate = ops
                candidate.remove(at: i)
                if FuzzRunner().run(candidate) != nil { ops = candidate } else { i += 1 }
            }
            return ops
        }

        @Test func でたらめな操作の列でも不変条件が保たれ中身が黙って消えない() async {
            var totalOps = 0
            var maxTabs = 0, maxDepth = 0, maxSpaces = 0, maxArchive = 0
            var failures: [String] = []
            let started = ContinuousClock.now
            for seed in 0..<UInt64(Self.sequences) {
                // ほかのテスト（WebKit の読み込み待ち）がメインで動けるようにする
                await Task.yield()
                var rng = SeededRandom(seed: seed)
                let ops = (0..<Self.opsPerSequence).map { _ in FuzzOp.random(&rng) }
                let runner = FuzzRunner()
                if let (index, problems) = runner.run(ops) {
                    let minimal = Self.minimize(Array(ops[...index]))
                    failures.append("種 \(seed)、\(index) 番目で \(problems)。縮めた列：\n  " + minimal.map(\.description).joined(separator: "\n  "))
                    if failures.count >= 5 { break }
                }
                totalOps += Self.opsPerSequence
                let s = runner.browser.state
                maxTabs = max(maxTabs, s.fuzzAllTabs.count)
                maxDepth = max(maxDepth, s.spaces.map { FuzzOp.depth($0.pinned) }.max() ?? 0)
                maxSpaces = max(maxSpaces, s.spaces.count)
                maxArchive = max(maxArchive, s.archive.count)
            }
            Self.report("ファズ：\(Self.sequences) 列 × \(Self.opsPerSequence)、計 \(totalOps) 操作、\(ContinuousClock.now - started)、破れ \(failures.count)。最大でタブ \(maxTabs)、フォルダの深さ \(maxDepth)、Space \(maxSpaces)、アーカイブ \(maxArchive)")
            if !failures.isEmpty { Self.report(failures.joined(separator: "\n\n")) }
            #expect(failures.isEmpty, "\(failures.joined(separator: "\n\n"))")
        }
    }
}
