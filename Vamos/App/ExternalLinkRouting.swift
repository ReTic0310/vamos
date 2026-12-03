import AppKit
import os

/// 外部リンクの振り分け（9.15）の組み立て：使い方を `SpaceRouter` に覚えさせ、ほかのアプリから来たリンクの Space を決めて開き、
/// 利用者の開き直し・移動を訂正として覚える。ウィンドウを持たないので、NSApp なしで試せる
@MainActor
final class ExternalLinkRouting {
    let router: SpaceRouter
    private weak var browser: Browser?
    private weak var runtime: TabRuntime?
    var now: () -> Date = Date.init
    /// プライベートのタブ（覚えない）
    var isPrivateTab: (UUID) -> Bool = { _ in false }
    /// 開く直前（Cookie を待ったあと）。開く先のウィンドウを今のウィンドウにする（9.15 複数ウィンドウ）
    var beforeOpen: () -> Void = {}
    /// 振り分けの知らせを出す（テストでは差し替える）
    var showNotice: (_ tabID: UUID, _ spaceName: String, _ undo: @escaping () -> Void) -> Void = { _, _, _ in }
    /// Cookie を待つ上限（リンクを開くのを遅らせない）
    var cookieTimeout: Duration = .milliseconds(600)
    /// プロファイルの Cookie（テストでは差し替える）
    lazy var cookieSource: @MainActor (UUID) async -> [HTTPCookie] = { [weak self] profile in
        await self?.runtime?.cookies(profileID: profile) ?? []
    }

    /// 振り分けて開いたタブ。訂正を見張る間だけ持つ（保存しない）
    struct Route: Equatable {
        var tabID: UUID
        var url: URL
        var domain: String
        var source: String?
        /// 振り分けなければ開いていた Space
        var from: UUID
        /// 開いた Space
        var to: UUID
        var at: Date
    }

    private(set) var routes: [UUID: Route] = [:]
    /// 訂正とみなす間
    static let correctionWindow: TimeInterval = 10 * 60
    /// タブごとの、最後に覚えたドメイン
    private var lastDomain: [UUID: String] = [:]
    /// 表示中のタブ（表示していた時間を覚える）
    private var active: (tab: UUID, space: UUID, domain: String, since: Date)?

    init(router: SpaceRouter, browser: Browser, runtime: TabRuntime) {
        self.router = router
        self.browser = browser
        self.runtime = runtime
        router.forgetSpaces(except: Set(browser.state.spaces.map(\.id)))
        // 裏に回ったら、表示していた時間を締める
        resignObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.pause() }
        }
    }

    nonisolated(unsafe) private var resignObserver: (any NSObjectProtocol)?

    deinit {
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
    }

    // MARK: 覚える

    /// 一番上の枠でページが確定した
    func pageCommitted(_ tabID: UUID, url: URL) {
        guard let browser, !isPrivateTab(tabID), let domain = SpaceRouter.domain(of: url), let space = spaceID(of: tabID, in: browser) else { return }
        let previous = lastDomain[tabID]
        lastDomain[tabID] = domain
        if let route = routes[tabID], route.domain == domain, previous == nil {
            // 振り分けて開いたこと自体は、使い方として数えない（自分で自分を強めない）
            return
        }
        router.recordVisit(domain: domain, spaceID: space, amount: previous == domain ? SpaceRouter.Weight.sameSiteNavigation : SpaceRouter.Weight.visit)
        // 振り分けたリンクを、別の Space で開き直した
        for route in routes.values where route.domain == domain && route.tabID != tabID && route.to != space {
            let routedGone = browser.state.tab(route.tabID) == nil
            if routedGone || stripFragment(route.url) == stripFragment(url) {
                router.recordCorrection(domain: domain, source: route.source, from: route.to, to: space)
                routes[route.tabID] = nil
            }
        }
        if active?.tab == tabID { creditActive(restartingWith: domain) }
    }

    /// 状態が変わった：表示中のタブの切り替えと、振り分けたタブの移動を見る
    func stateChanged() {
        guard let browser else { return }
        let date = now()
        // 振り分けたタブを、利用者が別の Space へ移した
        for route in routes.values {
            if date.timeIntervalSince(route.at) > Self.correctionWindow {
                routes[route.tabID] = nil
                continue
            }
            if let space = spaceID(of: route.tabID, in: browser), space != route.to {
                router.recordCorrection(domain: route.domain, source: route.source, from: route.to, to: space)
                routes[route.tabID] = nil
            }
        }
        let selected = browser.selectedTabID
        if active?.tab != selected || active?.space != browser.state.activeSpaceID {
            creditActive(restartingWith: nil)
        }
        for id in lastDomain.keys where browser.state.tab(id) == nil { lastDomain[id] = nil }
    }

    /// アプリが裏に回った・終了する：表示していた時間を締める
    func pause() {
        creditActive(restartingWith: nil)
        active = nil
    }

    private func creditActive(restartingWith domain: String?) {
        let date = now()
        if let active {
            router.recordActive(domain: active.domain, spaceID: active.space, seconds: date.timeIntervalSince(active.since))
        }
        active = nil
        guard let browser, let tab = browser.selectedTabID, !isPrivateTab(tab),
              let domain = domain ?? browser.state.tab(tab).flatMap({ SpaceRouter.domain(of: $0.url) }) else { return }
        active = (tab, browser.state.activeSpaceID, domain, date)
    }

    // MARK: 開く

    /// ほかのアプリから来たリンクを開く。一度に 20 件まで、最後のものを選ぶ
    /// - Parameters:
    ///   - current: 振り分けないときに開く Space（前面のウィンドウの Space）。nil なら今の Space
    ///   - source: 送り元のアプリのバンドル ID
    /// - Returns: 開いたタブと、その判定
    @discardableResult
    func open(_ urls: [URL], source: String?, current: UUID? = nil) async -> [(tabID: UUID, decision: SpaceRouter.Decision)] {
        let urls = Array(urls.prefix(20))
        guard let start = browser else { return [] }
        // 振り分けなければ開く Space。開く途中で今の Space が替わるので、先に決めておく
        let origin = current.flatMap { start.state.space($0) != nil ? $0 : nil } ?? start.state.activeSpaceID
        var decisions: [SpaceRouter.Decision] = []
        for url in urls {
            let evidence = await gatherEvidence(for: url)
            guard let browser else { return [] }
            decisions.append(router.decide(url: url, state: browser.state, current: origin, source: source, evidence: evidence))
        }
        guard let browser else { return [] }
        beforeOpen()
        var opened: [(UUID, SpaceRouter.Decision)] = []
        for (index, (url, decision)) in zip(urls, decisions).enumerated() {
            let select = index == urls.count - 1
            let id = browser.openTab(url: url, origin: .user, select: select, spaceID: decision.spaceID)
            if let source { router.recordSource(source, spaceID: decision.spaceID) }
            if decision.routed, let domain = decision.domain {
                routes[id] = Route(tabID: id, url: url, domain: domain, source: source, from: origin, to: decision.spaceID, at: now())
                if select, let name = browser.state.space(decision.spaceID)?.name {
                    showNotice(id, name) { [weak self] in self?.undo(id) }
                }
            }
            opened.append((id, decision))
        }
        return opened
    }

    /// 「今のSpaceで開き直す」：振り分ける前の Space へ移し、そちらを表示する。訂正として覚える
    func undo(_ tabID: UUID) {
        guard let browser, let route = routes.removeValue(forKey: tabID), browser.state.tab(tabID) != nil else { return }
        router.recordCorrection(domain: route.domain, source: route.source, from: route.to, to: route.from)
        if browser.state.activeSpaceID != route.to { browser.switchSpace(route.to) }
        browser.move(tabID, to: .space(route.from))
        browser.switchSpace(route.from)
        browser.selectTab(tabID)
    }

    // MARK: 材料

    func gatherEvidence(for url: URL) async -> SpaceRouter.Evidence {
        guard let browser, let runtime, let domain = SpaceRouter.domain(of: url) else { return .init() }
        let profiles = browser.state.profiles.map(\.id)
        var evidence = SpaceRouter.Evidence()
        // プロファイルが 1 つなら、アカウントの手がかりで Space は分けられない
        guard profiles.count > 1 else { return evidence }
        for entry in runtime.passwords.store.entries where SpaceRouter.domain(ofHost: PasswordOrigin(entry.origin)?.host ?? "") == domain {
            evidence.credentialProfiles.insert(entry.profileID)
        }
        for record in runtime.passkeys.store.records where SpaceRouter.domain(ofHost: record.rpID) == domain {
            evidence.credentialProfiles.insert(record.profileID)
        }
        let date = now()
        let timeout = cookieTimeout
        // Cookie を待つのは上限まで（リンクを開くのを遅らせない）。間に合わなければ Cookie の手がかりなしとする
        let cookies = cookieSource
        let fetch: @MainActor () async -> Set<UUID> = {
            var found: Set<UUID> = []
            for profile in profiles where SpaceRouter.hasSessionCookie(await cookies(profile), domain: domain, now: date) {
                found.insert(profile)
            }
            return found
        }
        evidence.cookieProfiles = await Self.first(fetch, orAfter: timeout, fallback: [])
        return evidence
    }

    // MARK: 部品

    /// `body` の答えか、`timeout` が過ぎたら `fallback` の、先に来たほう
    private static func first<T: Sendable>(_ body: @escaping @MainActor () async -> T, orAfter timeout: Duration, fallback: T) async -> T {
        let once = Once()
        return await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            Task { @MainActor in
                let value = await body()
                if once.claim() { continuation.resume(returning: value) }
            }
            // 待つ側はメインを使わない（メインが混んでいても上限で返す）
            Task.detached {
                try? await Task.sleep(for: timeout)
                if once.claim() { continuation.resume(returning: fallback) }
            }
        }
    }

    private final class Once: Sendable {
        private let done = OSAllocatedUnfairLock(initialState: false)
        func claim() -> Bool {
            done.withLock { done in
                defer { done = true }
                return !done
            }
        }
    }

    /// タブのある Space。お気に入りは、今の Space が同じプロファイルならそこ
    private func spaceID(of tabID: UUID, in browser: Browser) -> UUID? {
        switch browser.state.place(of: tabID) {
        case .tab(let space), .pinned(let space): space
        case .favorite(let profile): browser.activeSpace.profileID == profile ? browser.state.activeSpaceID : nil
        case nil: nil
        }
    }

    private func stripFragment(_ url: URL) -> String {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.fragment = nil
        return components?.string ?? url.absoluteString
    }
}

/// 送り元のアプリ：ほかのアプリからの「URL を開く」（GetURL）の Apple Event の送り元のプロセス。
/// 届いた Apple Event には、システムが送り元のプロセス ID（`keySenderPIDAttr`）を付ける（サンドボックスでも読める。テストで確かめた）
enum LinkSource {
    /// 今処理している Apple Event の送り元のバンドル ID（`application(_:open:)` の中で呼ぶ）
    static func currentSender() -> String? {
        NSAppleEventManager.shared().currentAppleEvent.flatMap(bundleID(of:))
    }

    static func bundleID(of event: NSAppleEventDescriptor) -> String? {
        senderPID(of: event).flatMap(bundleID(senderPID:))
    }

    static func senderPID(of event: NSAppleEventDescriptor) -> pid_t? {
        event.attributeDescriptor(forKeyword: keySenderPIDAttr).map { $0.int32Value }
    }

    /// 自分自身（Vamos の中から開いたもの）は送り元としない
    static func bundleID(senderPID pid: pid_t) -> String? {
        guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier else { return nil }
        return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
    }

    /// GetURL の Apple Event の URL
    static func urls(of event: NSAppleEventDescriptor) -> [URL] {
        guard let text = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return [] }
        return [url]
    }
}
