import Foundation

/// タブの自動アンロードで、どれを外すかを決める（F-11、9.4）。何を守るかは呼ぶ側（TabRuntime）が調べて渡す
enum UnloadPolicy {
    /// 読み込み済みの上限
    static let loadedLimit = 12
    /// メモリ逼迫（warning）で残す、最近使ったものの数
    static let keepOnWarning = 5
    /// 裏へ回ってからこの秒数は外さない
    static let grace: TimeInterval = 60

    struct Tab: Equatable, Sendable {
        var id: UUID
        /// 最後に表示した（表示から外れた）時刻
        var lastUsed: Date
    }

    /// 上限を超えた分を、最も長く使っていないものから。守るものしか残っていなければ、超えたままでよい
    static func overLimit(_ tabs: [Tab], protected: Set<UUID>, limit: Int = loadedLimit) -> [UUID] {
        let excess = tabs.count - limit
        guard excess > 0 else { return [] }
        return tabs.filter { !protected.contains($0.id) }
            .sorted { $0.lastUsed < $1.lastUsed }
            .prefix(excess)
            .map(\.id)
    }

    /// warning：最近使った 5 つと守るものを残して、ほかを外す
    static func onWarning(_ tabs: [Tab], protected: Set<UUID>) -> [UUID] {
        let recent = Set(tabs.sorted { $0.lastUsed > $1.lastUsed }.prefix(keepOnWarning).map(\.id))
        return tabs.filter { !protected.contains($0.id) && !recent.contains($0.id) }.map(\.id)
    }

    /// critical：守るもの（表示中と、カメラ・マイクの使用中）のほかをすべて外す
    static func onCritical(_ tabs: [Tab], protected: Set<UUID>) -> [UUID] {
        tabs.filter { !protected.contains($0.id) }.map(\.id)
    }
}
