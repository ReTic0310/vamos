import AppKit

/// ⌃Tab の切り替え（9.18）のキーの扱い。Arc と同じ【実測 2026-12-03】：
/// - ⌃ を押して Tab を短く押し、⌃ を離す：直前に使ったタブへ移る（もう一度で戻る）。一覧は出さない
/// - ⌃ を押したまま：少しして（または Tab をもう一度押すと）最近使った最大 5 つの一覧を出す。Tab で右へ、⌃⇧Tab で左へ（端で回る）
/// - ⌃ を離す：選んでいるタブへ移る（ほかの Space のタブなら、その Space へ移る）
/// - Esc：移らずに閉じる。一覧の項目にポインタを重ねると選び、押すとそこへ移る【未検証】
///
/// メニューのショートカットより先に見るため、ウィンドウ（VamosWindow）の performKeyEquivalent と sendEvent から呼ぶ
/// （イベントの監視は使わない。6.5）
@MainActor
final class TabSwitchController {
    /// ⌃ を押したまま、一覧を出すまでの間（短く押しただけなら出さない）
    static let showDelay: TimeInterval = 0.18

    enum Phase: Equatable {
        case idle
        /// ⌃Tab を押した。まだ一覧は出していない
        case pending(TabSwitcherSession)
        /// 一覧を出している
        case showing(TabSwitcherSession)
    }

    private(set) var phase: Phase = .idle

    /// 最近使った順の並び（先頭が今のタブ）と、先頭が今のタブか
    var recent: () -> (ids: [UUID], startsWithCurrent: Bool) = { ([], false) }
    /// そのタブへ移る
    var commit: (UUID) -> Void = { _ in }
    /// 一覧を出す・選びを変える（同じものを何度でも呼ぶ）・閉じる
    var present: (TabSwitcherSession) -> Void = { _ in }
    var dismiss: () -> Void = {}
    /// 一覧を出す直前（今のタブの絵を撮り直すなど）
    var willPresent: () -> Void = {}
    /// 時間をおいて呼ぶ。取り消しの手段を返す（テストでは差し替えて、時間を進めずに呼ぶ）
    var schedule: (TimeInterval, @escaping @MainActor () -> Void) -> () -> Void = { delay, work in
        let task = Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            work()
        }
        return { task.cancel() }
    }
    /// ⌃ が今も押されているか（離したのを取りこぼしたときの確かめ）
    var controlIsDown: () -> Bool = { NSEvent.modifierFlags.contains(.control) }

    private var cancelTimer: (() -> Void)?

    var isActive: Bool { phase != .idle }

    var session: TabSwitcherSession? {
        switch phase {
        case .idle: nil
        case .pending(let session), .showing(let session): session
        }
    }

    static let tabKey: UInt16 = 48
    static let escapeKey: UInt16 = 53

    /// キーのイベントを見る。受け取ったら true（ほかへ渡さない）
    func handle(_ event: NSEvent) -> Bool {
        switch event.type {
        case .keyDown:
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if event.keyCode == Self.tabKey, mods == [.control] || mods == [.control, .shift] {
                tab(reverse: mods.contains(.shift))
                return true
            }
            if event.keyCode == Self.escapeKey, isActive {
                cancel()
                return true
            }
            return false
        case .flagsChanged:
            if isActive, !event.modifierFlags.contains(.control) { finish() }
            return false
        default:
            return false
        }
    }

    /// ⌃Tab・⌃⇧Tab を押した
    func tab(reverse: Bool) {
        switch phase {
        case .idle:
            let (ids, startsWithCurrent) = recent()
            guard let session = TabSwitcherSession(recent: ids, startsWithCurrent: startsWithCurrent, reverse: reverse) else { return }
            phase = .pending(session)
            cancelTimer = schedule(Self.showDelay) { [weak self] in self?.timerFired() }
        case .pending(var session):
            // 押したまま 2 回目：すぐ出す
            session.move(reverse ? -1 : 1)
            show(session)
        case .showing(var session):
            session.move(reverse ? -1 : 1)
            phase = .showing(session)
            present(session)
        }
    }

    private func timerFired() {
        cancelTimer = nil
        guard case .pending(let session) = phase else { return }
        // 離したのを取りこぼしていたら、出さずに移る
        if controlIsDown() { show(session) } else { finish() }
    }

    private func show(_ session: TabSwitcherSession) {
        cancelTimer?()
        cancelTimer = nil
        phase = .showing(session)
        willPresent()
        present(session)
    }

    /// ⌃ を離した：選んでいるタブへ移る
    func finish() {
        guard let session else { return }
        end()
        if let target = session.target { commit(target) }
    }

    /// Esc・ウィンドウが前でなくなった：移らずに閉じる
    func cancel() {
        guard isActive else { return }
        end()
    }

    /// 一覧の項目にポインタを重ねた【未検証】
    func hover(_ index: Int) {
        guard case .showing(var session) = phase else { return }
        session.select(index)
        phase = .showing(session)
        present(session)
    }

    /// 一覧の項目を押した【未検証】
    func click(_ index: Int) {
        guard case .showing(var session) = phase else { return }
        session.select(index)
        phase = .showing(session)
        finish()
    }

    private func end() {
        let wasShowing: Bool
        if case .showing = phase { wasShowing = true } else { wasShowing = false }
        cancelTimer?()
        cancelTimer = nil
        phase = .idle
        if wasShowing { dismiss() }
    }
}
