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
