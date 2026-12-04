import Foundation

/// Arc からの取り込みの、読む → 選ぶ → 足す（9.12）。はじめの案内とメニューの両方から使う。
/// 読むのは裏で、足すのはメインで行う
@MainActor
enum ArcImportFlow {
    /// 読んだもの（まだ何も足していない）
    struct Plan: Sendable {
        let source: AppDelegate.ArcSource
        let result: ArcImport.Result
        /// Arc のプロファイルのフォルダ名 → 履歴
        let histories: [String: [HistoryEntry]]

        /// 履歴を読めたか（StorableSidebar.json だけを選んだときは読めない）
        var hasHistory: Bool { source.userData != nil }
        var historyCount: Int { histories.values.reduce(0) { $0 + $1.count } }
    }

    /// 利用者が選んだもの。`spaces` は `result.spaces` の位置
    struct Choice: Equatable, Sendable {
        var spaces: Set<Int>
        var today: Bool
        var favorites: Bool
        var history: Bool
    }

    /// 足したもの（数を確かめる試験と、これからの表示のため）
    struct Summary: Equatable, Sendable {
        var spaces = 0
        var pinned = 0
        var folders = 0
        var today = 0
        var favorites = 0
        var history = 0
        var profiles: [String] = []

        var isEmpty: Bool { spaces == 0 && favorites == 0 && history == 0 }
    }

    enum Failure: Error, Equatable {
        case notSidebar
        case unreadable

        var message: String {
            switch self {
            case .notSidebar: String(localized: "Space の一覧が見つかりません。Arc のフォルダか、その中の StorableSidebar.json を選んでください。")
            case .unreadable: String(localized: "StorableSidebar.json を読めません。Arc のフォルダを選んでください。")
            }
        }
    }

    /// 読む（裏で）。履歴は Arc の使っているファイルを一時フォルダへ写して読む
    nonisolated static func load(_ source: AppDelegate.ArcSource) async -> Result<Plan, Failure> {
        await Task.detached {
            let result: ArcImport.Result
            do {
                let localState = source.userData.flatMap { ChromeImport.read($0.appending(path: "Local State")) }
                guard let data = ChromeImport.read(source.sidebar) else { return .failure(.unreadable) }
                result = try ArcImport.parse(data, localState: localState)
            } catch {
                return .failure((error as? ArcImport.Failure) == .notSidebar ? .notSidebar : .unreadable)
            }
            let since = Date().addingTimeInterval(-HistoryStore.retention)
            var histories: [String: [HistoryEntry]] = [:]
            for directory in ["Default"] + result.customProfiles {
                guard let file = source.history(directory), FileManager.default.fileExists(atPath: file.path) else { continue }
                histories[directory] = ArcHistory.read(file, since: since)
            }
            return .success(Plan(source: source, result: result, histories: histories))
        }.value
    }

    /// 初めに選んでおくもの：まだ取り込んでいない Space すべてと、今日のタブ・お気に入り・履歴
    static func defaultChoice(_ plan: Plan, browser: Browser) -> Choice {
        Choice(spaces: Set(plan.result.spaces.indices.filter { !browser.alreadyImported(plan.result.spaces[$0]) }),
               today: plan.result.todayCount > 0, favorites: plan.result.favoriteCount > 0, history: plan.hasHistory && plan.historyCount > 0)
    }

    /// 選んだものだけを足す。いまの Space と項目は残したまま、後ろに足す
    @discardableResult
    static func apply(_ plan: Plan, _ choice: Choice, browser: Browser, history: HistoryStore?, directory: URL) -> Summary {
        var filtered = plan.result
        filtered.spaces = plan.result.spaces.indices
            .filter { choice.spaces.contains($0) && !browser.alreadyImported(plan.result.spaces[$0]) }
            .map { plan.result.spaces[$0] }
        if !choice.favorites { filtered.favorites = [:] }
        var summary = Summary()
        let profilesBefore = Set(browser.state.profiles.map(\.id))
        let favoritesBefore = browser.state.profiles.reduce(0) { $0 + $1.favorites.count }
        if !filtered.spaces.isEmpty || !filtered.favorites.isEmpty {
            ImportCopies.keep(plan.source.sidebar, in: directory)
            browser.importArc(filtered, includeToday: choice.today)
            summary.spaces = filtered.spaces.count
            summary.pinned = filtered.pinnedCount
            summary.folders = filtered.folderCount
            summary.today = choice.today ? filtered.todayCount : 0
            summary.favorites = browser.state.profiles.reduce(0) { $0 + $1.favorites.count } - favoritesBefore
        }
        if choice.history {
            // 履歴は、その Arc のプロファイルに当たる Vamos のプロファイルがあるものだけ混ぜる
            for (folder, profileID) in browser.arcProfileDirectories(plan.result) {
                guard let entries = plan.histories[folder], !entries.isEmpty else { continue }
                history?.merge(profileID: profileID, entries: entries)
                summary.history += entries.count
            }
        }
        summary.profiles = browser.state.profiles.filter { !profilesBefore.contains($0.id) }.map(\.name)
        return summary
    }
}
