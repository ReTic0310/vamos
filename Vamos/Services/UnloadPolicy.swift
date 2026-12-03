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

    /// 上限を超えた分を、最も長く使っていないものから。守るものしか残っていなければ、超えたままでよい。
    /// `resident`（通知を許可したお気に入りとピン留め。いつも読み込んでおくもの）は上限に数えず、外しもしない
    /// （数えると、その分だけほかのタブが外され続ける）
    static func overLimit(_ tabs: [Tab], protected: Set<UUID>, resident: Set<UUID> = [], limit: Int = loadedLimit) -> [UUID] {
        let counted = tabs.filter { !resident.contains($0.id) }
        let excess = counted.count - limit
        guard excess > 0 else { return [] }
        return counted.filter { !protected.contains($0.id) }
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
        /// 利用者が入力欄に打ち込み、まだ送っていない（UnsavedInput）。アンロードすると打った文字を失う
        var unsavedInput = false
        /// 読み込み済みのページが開いた窓の、開いた元（ログインの窓などが `window.opener` で結果を返す先）。
        /// アンロードすると窓との関係が切れて戻せないので、窓のタブがあるあいだは critical でも守る
        var openerOfLivePopup = false
        /// 最後に表示した（表示から外れた）ときからの秒数
        var idle: TimeInterval = .infinity
    }

    enum Protection: Equatable, Sendable {
        case keep
        case unload
        /// 音や動画を再生中なら守る（調べるのに時間がかかるので、ほかで決まらないときだけ聞く）
        case keepIfPlaying
    }

    /// アンロードしないタブ（9.4）。critical のときは、表示中・カメラ・マイクの使用中・送っていない入力のあるもの・
    /// 読み込み済みの窓の開いた元だけを残す
    static func protection(_ s: Signals, critical: Bool) -> Protection {
        if s.displayed || s.capturing || s.unsavedInput || s.openerOfLivePopup { return .keep }
        if critical { return .unload }
        if s.loading || s.fullscreen || s.downloading || s.notifies || s.idle < grace { return .keep }
        return .keepIfPlaying
    }

    /// 自動アーカイブで移さないタブ（9.5）：カメラ・マイクの使用中と、音や動画の再生中。表示中と分割の相手は Browser が見る
    static func archiveProtection(_ s: Signals) -> Protection {
        s.capturing ? .keep : .keepIfPlaying
    }
}

/// 再生中かをまとめて尋ねる 1 回分（TabRuntime）。答えが揃うか、期限で `finish` されたら一度だけ返す。
/// 答えなかったタブは守る側に入れる（応答しないページを、再生中でないと決めつけて外さない）
@MainActor
final class PlaybackQuery {
    private var pending: Set<UUID>
    private var playing = Set<UUID>()
    var continuation: CheckedContinuation<Set<UUID>, Never>?

    init(pending: Set<UUID>) { self.pending = pending }

    func answer(_ id: UUID, playing isPlaying: Bool) {
        guard continuation != nil, pending.remove(id) != nil else { return }
        if isPlaying { playing.insert(id) }
        if pending.isEmpty { finish() }
    }

    /// 今までの答えと、まだ答えていないタブを返す。2 回目からは何もしない
    func finish() {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(returning: playing.union(pending))
    }
}

/// ページのプロセスが落ちたときにどうするか（9.4）
enum CrashPolicy {
    /// この秒数のうちに 2 回落ちたら、自動では読み込み直さない（重いページが数十秒おきに落とされ続けても、読み込みを繰り返さない）
    static let window: TimeInterval = 5 * 60

    enum Response: Equatable, Sendable {
        /// 裏のタブ：アンロードにする
        case discard
        /// 表示中：1 回だけ読み込み直す
        case reload
        /// 表示中で繰り返し落ちた：「再読み込み」のボタンを出して止める
        case showError
    }

    /// - Parameter recentCrashes: このタブの前の落ちた時刻（`record` で覚えたもの）
    static func response(displayed: Bool, recentCrashes: [Date], now: Date) -> Response {
        guard displayed else { return .discard }
        return recentCrashes.contains { now.timeIntervalSince($0) < window } ? .showError : .reload
    }

    /// 落ちた時刻を足し、窓を過ぎたものを捨てる
    static func record(_ crashes: [Date], now: Date) -> [Date] {
        crashes.filter { now.timeIntervalSince($0) < window } + [now]
    }
}
