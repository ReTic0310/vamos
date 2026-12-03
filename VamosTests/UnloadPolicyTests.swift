import Foundation
import Testing
@testable import Vamos

/// タブの自動アンロード（F-11、9.4）
struct UnloadPolicyTests {
    /// 0 番が最も古い
    private func tabs(_ count: Int) -> [UnloadPolicy.Tab] {
        (0..<count).map { UnloadPolicy.Tab(id: UUID(), lastUsed: Date(timeIntervalSince1970: Double($0) * 100)) }
    }

    @Test func 上限までは外さない() {
        #expect(UnloadPolicy.overLimit(tabs(12), protected: []).isEmpty)
    }

    @Test func 上限を超えた分を古いものから外す() {
        let all = tabs(15)
        #expect(UnloadPolicy.overLimit(all, protected: []) == all.prefix(3).map(\.id))
        // 守るものは飛ばして、次に古いものを外す
        let protected: Set = [all[0].id, all[1].id]
        #expect(UnloadPolicy.overLimit(all, protected: protected) == [all[2].id, all[3].id, all[4].id])
    }

    @Test func 守るものしか残っていなければ超えたままでよい() {
        let all = tabs(14)
        let protected = Set(all.prefix(13).map(\.id))
        #expect(UnloadPolicy.overLimit(all, protected: protected) == [all[13].id])
        #expect(UnloadPolicy.overLimit(all, protected: Set(all.map(\.id))).isEmpty)
    }

    @Test func warningでは最近の5つを残す() {
        let all = tabs(8)
        let ids = UnloadPolicy.onWarning(all, protected: [all[0].id])
        #expect(Set(ids) == Set([all[1].id, all[2].id]))
    }

    @Test func criticalでは守るもの以外をすべて外す() {
        let all = tabs(8)
        let ids = UnloadPolicy.onCritical(all, protected: [all[7].id])
        #expect(Set(ids) == Set(all.prefix(7).map(\.id)))
    }
}

/// アンロードしないタブの判定（9.4）。ここを誤ると、裏で続いているビデオ通話や再生が切れる
struct UnloadProtectionTests {
    typealias S = UnloadPolicy.Signals
    private let idle = UnloadPolicy.grace + 1

    @Test func どれか1つでも当てはまれば守る() {
        let each: [S] = [
            S(displayed: true, idle: idle),
            S(capturing: true, idle: idle),
            S(loading: true, idle: idle),
            S(fullscreen: true, idle: idle),
            S(downloading: true, idle: idle),
            S(notifies: true, idle: idle),
            S(idle: UnloadPolicy.grace - 1),
        ]
        for s in each { #expect(UnloadPolicy.protection(s, critical: false) == .keep, "\(s)") }
    }

    @Test func 何もなければ再生中かどうかで決める() {
        #expect(UnloadPolicy.protection(S(idle: idle), critical: false) == .keepIfPlaying)
        // 60 秒ちょうどで猶予は終わる
        #expect(UnloadPolicy.protection(S(idle: UnloadPolicy.grace), critical: false) == .keepIfPlaying)
    }

    @Test func 読み込み済みの窓の開いた元はcriticalでも守る() {
        #expect(UnloadPolicy.protection(S(openerOfLivePopup: true, idle: idle), critical: false) == .keep)
        #expect(UnloadPolicy.protection(S(openerOfLivePopup: true, idle: idle), critical: true) == .keep)
    }

    @Test func criticalでは表示中とカメラ_マイクだけを守り_再生は調べない() {
        #expect(UnloadPolicy.protection(S(displayed: true), critical: true) == .keep)
        #expect(UnloadPolicy.protection(S(capturing: true), critical: true) == .keep)
        let others: [S] = [S(loading: true), S(fullscreen: true), S(downloading: true), S(notifies: true), S(idle: 0), S(idle: idle)]
        for s in others { #expect(UnloadPolicy.protection(s, critical: true) == .unload, "\(s)") }
    }

    @Test func 自動アーカイブではカメラ_マイクと再生中を守る() {
        #expect(UnloadPolicy.archiveProtection(S(capturing: true)) == .keep)
        #expect(UnloadPolicy.archiveProtection(S()) == .keepIfPlaying)
        // 読み込み中や猶予はアーカイブを止めない（表示中と分割の相手は Browser が見る）
        #expect(UnloadPolicy.archiveProtection(S(loading: true, idle: 0)) == .keepIfPlaying)
    }
}

/// ページのプロセスが落ちたとき（9.4）
struct CrashPolicyTests {
    @Test func 裏のタブはアンロードにし_読み込み直さない() {
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(CrashPolicy.response(displayed: false, recentCrashes: [], now: t) == .discard)
        #expect(CrashPolicy.response(displayed: false, recentCrashes: [t], now: t + 1) == .discard)
    }

    /// 自動で読み込み直すのは 5 分に 1 回まで。5 分のうちに 2 回落ちたらエラーを出して止め、落ち続けても読み込みを繰り返さない
    @Test func 表示中は1回だけ読み込み直し_5分以内に再び落ちたらエラーを出す() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var crashes: [Date] = []
        func crash(at t: Date) -> CrashPolicy.Response {
            let r = CrashPolicy.response(displayed: true, recentCrashes: crashes, now: t)
            crashes = CrashPolicy.record(crashes, now: t)
            return r
        }
        #expect(crash(at: t0) == .reload)
        #expect(crash(at: t0 + 5) == .showError)
        #expect(crash(at: t0 + 11) == .showError)
        #expect(crash(at: t0 + 299) == .showError)
        // 窓の中に前の落ちた時刻がなくなれば、また 1 回だけ読み込み直す
        #expect(crash(at: t0 + 299 + 300) == .reload)
        #expect(crash(at: t0 + 299 + 300 + 60) == .showError)
        // 記録は窓の中のものだけを残す（増え続けない）
        #expect(crashes.count == 2)
    }
}
