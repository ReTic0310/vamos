import Foundation

/// ⌃Tab の切り替え（9.18）の 1 回分。⌃ を押してから離すまで。
/// 並びは最近使った順（先頭が今のタブ）で最大 5 つ。Tab で右へ、⌃⇧Tab で左へ進み、端では反対の端へ回る。
/// Arc と同じ【実測 2026-12-03】
struct TabSwitcherSession: Equatable {
    /// 並べる数の上限（Arc と同じ 5 つ【実測】）
    static let limit = 5

    let items: [UUID]
    /// 先頭が今のタブか（選んでいるタブのない空の状態では、先頭も選べる候補）
    let startsWithCurrent: Bool
    private(set) var selection: Int

    /// 候補が 1 つもなければ（今のタブだけなら）nil
    /// - Parameter reverse: ⌃⇧Tab で始めたか（最初の選択を末尾にする）
    init?(recent: [UUID], startsWithCurrent: Bool, reverse: Bool = false) {
        let items = Array(recent.prefix(Self.limit))
        guard items.count >= (startsWithCurrent ? 2 : 1) else { return nil }
        self.items = items
        self.startsWithCurrent = startsWithCurrent
        if reverse {
            selection = items.count - 1
        } else {
            selection = startsWithCurrent ? 1 : 0
        }
    }

    /// Tab（+1）と ⌃⇧Tab（−1）。端では反対の端へ回る
    mutating func move(_ step: Int) {
        let count = items.count
        selection = ((selection + step) % count + count) % count
    }

    /// ポインタを重ねた・押した項目を選ぶ
    mutating func select(_ index: Int) {
        guard items.indices.contains(index) else { return }
        selection = index
    }

    var selected: UUID { items[selection] }

    /// 離したときに移る先。今のタブのままなら nil
    var target: UUID? {
        startsWithCurrent && selection == 0 ? nil : selected
    }
}
