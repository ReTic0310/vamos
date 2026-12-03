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

extension UnloadPolicy {
    /// 1 つのタブを守るかを決める材料（TabRuntime が WebView から集める）
    struct Signals: Sendable {
        /// 表示中（分割の両方を含む）
        var displayed = false
        /// カメラかマイクを使用中
        var capturing = false
        var loading = false
        var fullscreen = false
        var downloading = false
        /// 通知を許可したサイトのお気に入りとピン留め
        var notifies = false
        /// 最後に表示した（表示から外れた）ときからの秒数
        var idle: TimeInterval = .infinity
    }

    enum Protection: Equatable, Sendable {
        case keep
        case unload
        /// 音や動画を再生中なら守る（調べるのに時間がかかるので、ほかで決まらないときだけ聞く）
        case keepIfPlaying
    }

    /// アンロードしないタブ（9.4）。critical のときは、表示中とカメラ・マイクの使用中だけを残す
    static func protection(_ s: Signals, critical: Bool) -> Protection {
        if s.displayed || s.capturing { return .keep }
        if critical { return .unload }
        if s.loading || s.fullscreen || s.downloading || s.notifies || s.idle < grace { return .keep }
        return .keepIfPlaying
    }

    /// 自動アーカイブで移さないタブ（9.5）：カメラ・マイクの使用中と、音や動画の再生中。表示中と分割の相手は Browser が見る
    static func archiveProtection(_ s: Signals) -> Protection {
        s.capturing ? .keep : .keepIfPlaying
    }
}

/// ページのプロセスが落ちたときにどうするか（9.4）
enum CrashPolicy {
    /// この秒数のうちに再び落ちたら、自動では読み込み直さない
    static let window: TimeInterval = 10

    enum Response: Equatable, Sendable {
        /// 裏のタブ：アンロードにする
        case discard
        /// 表示中：1 回だけ読み込み直す
        case reload
        /// 表示中で繰り返し落ちた：「再読み込み」のボタンを出して止める
        case showError
    }

    /// - Parameter lastCrash: 前に自動で読み込み直した時刻。`.reload` のときは呼ぶ側が `now` を記録する
    static func response(displayed: Bool, lastCrash: Date?, now: Date) -> Response {
        guard displayed else { return .discard }
        if let lastCrash, now.timeIntervalSince(lastCrash) < window { return .showError }
        return .reload
    }
}
