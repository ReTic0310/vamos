import Foundation

/// 同じタブを 2 つ以上のウィンドウが選んでいるときに、どのウィンドウが本物の Web 表示を持つか（9.15）。
/// 1 つのタブの Web 表示は、同時には 1 つのウィンドウにしか載せられない。決まりはここだけに置く。
///
/// Arc と同じ決まり【実測 2026-12-03】：
/// - 最後にそのタブを選んだウィンドウ、または最後にその画面をクリックしたウィンドウが持つ
/// - ほかのウィンドウは、手放したときのページの写し（Space の色で淡くしたもの）を出す
/// - 持っているウィンドウがほかのタブへ移ったら、まだそのタブを選んでいるウィンドウが自動で持つ
@MainActor
final class TabDisplay {
    /// タブ → 載せているウィンドウ
    private var owners: [UUID: UUID] = [:]

    /// ウィンドウがタブを選んだ（表示し始めた）
    func selected(_ tab: UUID, in window: UUID) {
        owners[tab] = window
    }

    /// そのウィンドウにタブを載せてよいか。載せているウィンドウがもう表示していなければ、こちらへ移す
    /// - Parameter wants: そのウィンドウが、今そのタブを表示したいか
    func shows(_ tab: UUID, in window: UUID, wants: (UUID) -> Bool) -> Bool {
        if let owner = owners[tab], owner != window, wants(owner) { return false }
        owners[tab] = window
        return true
    }

    /// 載せているウィンドウ（表示したいときだけ）
    func owner(of tab: UUID, wants: (UUID) -> Bool) -> UUID? {
        owners[tab].flatMap { wants($0) ? $0 : nil }
    }

    func windowClosed(_ window: UUID) {
        owners = owners.filter { $0.value != window }
    }

    func tabsRemoved(_ tabs: some Sequence<UUID>) {
        for tab in tabs { owners[tab] = nil }
    }
}
