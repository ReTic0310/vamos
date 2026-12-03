import AppKit
import os

/// 外部リンクの振り分け（9.15）の組み立て：ふだんの使い方を `SpaceRouter` に学ばせ、ほかのアプリから来たリンクの Space を決めて開く。
/// 何も知らせない。利用者のふだんの動き（別の Space へ移した・別の Space で開き直した）だけを、訂正として学ぶ。
/// ウィンドウを持たないので、NSApp なしで試せる
@MainActor
final class ExternalLinkRouting {
    let router: SpaceRouter
    private weak var browser: Browser?
    private weak var runtime: TabRuntime?
    var now: () -> Date = Date.init
    /// プライベートのタブ（学ばない・中身を取りに行かない）
    var isPrivateTab: (UUID) -> Bool = { _ in false }
    /// Cookie を待つ上限（リンクを開くのを遅らせない）
    var cookieTimeout: Duration = .milliseconds(600)
    /// 判定全体の上限。過ぎたら、そこまでの材料で決める（決めかねていれば今の Space）
    var decisionBudget: Duration = .milliseconds(1500)
    /// プロファイルの Cookie（テストでは差し替える）
    lazy var cookieSource: @MainActor (UUID) async -> [HTTPCookie] = { [weak self] profile in
        await self?.runtime?.cookies(profileID: profile) ?? []
    }
    /// リンクの中身（動画の題名・チャンネル、会議の予定）。nil なら URL だけで決める（テストの既定）
    var contentSource: (@MainActor (URL, Date) async -> RoutingFeatures.Content?)?
    /// 決めかねたときに聞く相手（Apple Intelligence）。nil なら聞かない
    var advisor: (any RoutingAdvisor)?

    /// 学ぶ量
    enum Weight {
        /// 同じサイトの中での移動は、新しく来たときのこの割合
        static let sameSiteNavigation = 0.3
        /// これより短く見たページは、そこで使ったとはみなさない（暗黙の手がかりの雑音を除く）
        static let minDwell: TimeInterval = 10

        /// 見ていた時間の重み：10 秒未満は 0、10 秒で 0.4、10 分で 1（対数で伸び、そこで止まる）
        static func dwell(_ seconds: TimeInterval) -> Double {
            guard seconds >= minDwell else { return 0 }
            return min(1, 0.4 + 0.6 * log(1 + (seconds - minDwell) / 20) / log(1 + 590 / 20))
        }
        /// 振り分けたタブを、利用者が別の Space へ移した（いちばん確か）
        static let moved = 3.0
        /// 同じ URL を別の Space で開き直した
        static let reopenedSameURL = 2.0
        /// すぐ閉じて（`quickClose` 以内）、同じ URL を別の Space で開いた
        static let reopenedAfterQuickClose = 1.5
        /// 閉じたあと、同じサイトを別の Space で開いた（あいまい）
        static let reopenedSameSite = 1.0
        /// 直されなかった：振り分けた Space で合っていた
        static let keptRouted = 0.5
        /// 直されなかった：今の Space で開いて合っていた
        static let keptDefault = 0.3
    }

    /// 振り分けて開いたタブ（今の Space で開いたものも含む）。訂正を見張る間だけ持つ（保存しない）
    struct Route {
        var tabID: UUID
        var url: URL
        var domain: String
        var example: RoutingExample
        /// 振り分けなければ開いていた Space
        var from: UUID
        /// 開いた Space
        var to: UUID
        var routed: Bool
        var at: Date
        /// Apple Intelligence が選んだ Space
        var advisorPick: UUID?
        /// 閉じた時刻（すぐ閉じたかを見る）
        var closedAt: Date?
    }

    private(set) var routes: [UUID: Route] = [:]
    /// 訂正とみなす間
    static let correctionWindow: TimeInterval = 10 * 60
    /// これより早く閉じたら「すぐ閉じた」
    static let quickClose: TimeInterval = 5

    /// 学ぶ途中のページ（タブごと）。題名が来るのと、表示していた時間を待ってから学ぶ
    struct Visit {
        var space: UUID
        var url: URL
        var domain: String
        var date: Date
        var content: RoutingFeatures.Content
        /// 新しく来た（1）か、同じサイトの中の移動か
        var base: Double
        /// 表示していた秒数（アプリが前面で、そのタブを選んでいた間）
        var dwell: TimeInterval = 0
        /// 振り分けて開いた最初のページ（自分で自分を強めないよう、ここでは学ばない）
        var fromRoute: Bool
    }

    private(set) var visits: [UUID: Visit] = [:]
    /// 表示中のタブ（表示していた時間を数える）
    private var active: (tab: UUID, since: Date)?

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

    // MARK: ふだんの使い方から学ぶ

    /// 一番上の枠でページが確定した
    func pageCommitted(_ tabID: UUID, url: URL) {
        guard let browser, !isPrivateTab(tabID), let domain = SpaceRouter.domain(of: url), let space = spaceID(of: tabID, in: browser) else { return }
        let previous = visits[tabID]
        let date = now()
        credit(tabID, until: date)
        finishVisit(tabID)
        var fromRoute = false
        if let route = routes[tabID], previous == nil, route.domain == domain { fromRoute = true }
        visits[tabID] = Visit(space: space, url: url, domain: domain, date: date, content: .init(),
                              base: previous?.domain == domain ? Weight.sameSiteNavigation : 1, fromRoute: fromRoute)
        // 振り分けたリンクを、別の Space で開き直した
        for route in routes.values where route.tabID != tabID && route.domain == domain && route.to != space {
            let sameURL = stripFragment(route.url) == stripFragment(url)
            let closed = route.closedAt != nil || browser.state.tab(route.tabID) == nil
            let weight: Double
            if sameURL {
                if let closedAt = route.closedAt, closedAt.timeIntervalSince(route.at) < Self.quickClose {
                    weight = Weight.reopenedAfterQuickClose
                } else {
                    weight = Weight.reopenedSameURL
                }
            } else if closed {
                weight = Weight.reopenedSameSite
            } else {
                continue
            }
            correct(route, to: space, weight: weight)
        }
        enrich(tabID, url: url)
    }

    /// 題名が分かった（学ぶ特徴に足す）
    func titleChanged(_ tabID: UUID, url: URL, title: String) {
        guard var visit = visits[tabID], visit.url == url, !title.isEmpty else { return }
        visit.content.title = String(title.prefix(200))
        visits[tabID] = visit
    }

    /// 動画のチャンネルや会議の予定を、あとから足す（プライベートのタブでは取りに行かない）
    private func enrich(_ tabID: UUID, url: URL) {
        guard let contentSource, !isPrivateTab(tabID),
              RoutingContentFetcher.oEmbedEndpoint(for: url) != nil || RoutingFeatures.meetingCode(url) != nil else { return }
        let date = now()
        Task { [weak self] in
            guard let content = await contentSource(url, date), let self, var visit = self.visits[tabID], visit.url == url else { return }
            visit.content.channel = content.channel
            visit.content.channelName = content.channelName
            visit.content.event = content.event
            if visit.content.title == nil { visit.content.title = content.title }
            self.visits[tabID] = visit
        }
    }

    /// 学ぶ途中のページを締めて学ぶ
    private func finishVisit(_ tabID: UUID) {
        guard let visit = visits.removeValue(forKey: tabID), !visit.fromRoute, let browser else { return }
        let weight = visit.base * Weight.dwell(visit.dwell)
        guard weight > 0, browser.state.space(visit.space) != nil else { return }
        let evidence = credentialEvidence(domain: visit.domain)
        let example = router.example(url: visit.url, content: visit.content, date: visit.date, state: browser.state, evidence: evidence)
        router.learn(example, space: visit.space, weight: weight)
    }

    /// 状態が変わった：振り分けたタブの移動・閉じたこと、表示中のタブの切り替えを見る
    func stateChanged() {
        guard let browser else { return }
        let date = now()
        for route in routes.values {
            let place = spaceID(of: route.tabID, in: browser)
            if browser.state.tab(route.tabID) == nil {
                if route.closedAt == nil { routes[route.tabID]?.closedAt = date }
            } else if let place, place != route.to {
                // 振り分けたタブを、利用者が別の Space へ移した
                correct(route, to: place, weight: Weight.moved)
                continue
            }
            if date.timeIntervalSince(route.at) > Self.correctionWindow { settle(route) }
        }
        if let active, active.tab != browser.selectedTabID {
            credit(active.tab, until: date)
            self.active = nil
        }
        if active == nil, let tab = browser.selectedTabID, !isPrivateTab(tab) { active = (tab, date) }
        for id in visits.keys where browser.state.tab(id) == nil { finishVisit(id) }
    }

    /// アプリが裏に回った・終了する：表示していた時間を締め、学ぶ途中のページを学ぶ
    func pause() {
        if let active { credit(active.tab, until: now()) }
        active = nil
        for id in Array(visits.keys) { finishVisit(id) }
        let date = now()
        for route in routes.values where date.timeIntervalSince(route.at) > Self.correctionWindow { settle(route) }
    }

    /// プロファイルを消した：今はない Space（消したプロファイルの Space）の重みだけを捨てる。ほかの Space の学習・塩・控えは残す。
    /// プロファイルは Space がなくなってから消せる（Browser.canDeleteProfile）ので、ふつうは何も変わらない
    func forgetRemovedSpaces() {
        guard let browser else { return }
        router.forgetSpaces(except: Set(browser.state.spaces.map(\.id)))
    }

    /// 履歴を消した：学んだ内容（控えを含む）と、学ぶ途中のページ・見張っている振り分けを捨てる（9.15）
    func forgetLearned() {
        visits = [:]
        routes = [:]
        if let active { self.active = (active.tab, now()) }
        router.clear()
    }

    /// 表示していたタブの、ここまでの時間を足す
    private func credit(_ tabID: UUID, until date: Date) {
        guard let active, active.tab == tabID else { return }
        if var visit = visits[tabID] {
            visit.dwell += max(0, date.timeIntervalSince(active.since))
            visits[tabID] = visit
        }
        self.active = (tabID, date)
    }

    // MARK: 訂正と、直されなかったもの

    private func correct(_ route: Route, to space: UUID, weight: Double) {
        routes[route.tabID] = nil
        guard route.to != space else { return }
        router.learn(route.example, space: space, weight: weight, calibrate: true)
        if let pick = route.advisorPick { router.recordAdvisor(kept: pick == space) }
    }

    /// 訂正の間が過ぎた：開いた Space で合っていた
    private func settle(_ route: Route) {
        routes[route.tabID] = nil
        // すぐ閉じただけ（開き直していない）なら、合っていたとも言えない
        if let closedAt = route.closedAt, closedAt.timeIntervalSince(route.at) < Self.quickClose { return }
        router.learn(route.example, space: route.to, weight: route.routed ? Weight.keptRouted : Weight.keptDefault, calibrate: true)
        if let pick = route.advisorPick { router.recordAdvisor(kept: pick == route.to) }
    }

    // MARK: 開く

    /// ほかのアプリから来たリンクを開く。一度に 20 件まで、最後のものを選ぶ
    /// - Parameters:
    ///   - current: 振り分けないときに開く Space（前面のウィンドウの Space）。nil なら今の Space
    ///   - source: 送り元のアプリのバンドル ID
    ///   - beforeOpen: 開く直前（判定と Cookie を待ったあと）。開く先のウィンドウを決め直して今のウィンドウにする（9.16 複数ウィンドウ）。
    ///     呼び出しごとに渡す（同時に来たリンクどうしで、ほかの呼び出しの開く先を使わない）
    /// - Returns: 開いたタブと、その判定
    @discardableResult
    func open(_ urls: [URL], source: String?, current: UUID? = nil,
              beforeOpen: () -> Void = {}) async -> [(tabID: UUID, decision: SpaceRouter.Decision)] {
        let urls = Array(urls.prefix(20))
        guard let start = browser else { return [] }
        // 振り分けなければ開く Space。開く途中で今の Space が替わるので、先に決めておく
        let origin = current.flatMap { start.state.space($0) != nil ? $0 : nil } ?? start.state.activeSpaceID
        var judged: [Judgement] = []
        for url in urls {
            judged.append(await judge(url, source: source, origin: origin))
        }
        guard let browser else { return [] }
        beforeOpen()
        var opened: [(UUID, SpaceRouter.Decision)] = []
        for (index, judgement) in judged.enumerated() {
            let select = index == judged.count - 1
            let decision = judgement.decision
            let id = browser.openTab(url: judgement.url, origin: .user, select: select, spaceID: decision.spaceID)
            if let domain = decision.domain {
                routes[id] = Route(tabID: id, url: judgement.url, domain: domain, example: judgement.example, from: origin, to: decision.spaceID,
                                   routed: decision.routed, at: now(), advisorPick: judgement.advisorPick)
            }
            opened.append((id, decision))
        }
        return opened
    }

    struct Judgement {
        var url: URL
        var decision: SpaceRouter.Decision
        var example: RoutingExample
        var advisorPick: UUID?
    }

    /// 1 つのリンクの判定：材料（Cookie・中身）を上限まで集め、学習器で決める。決めかねて中身があれば Apple Intelligence にも聞く
    func judge(_ url: URL, source: String?, origin: UUID) async -> Judgement {
        let clock = ContinuousClock()
        let deadline = clock.now + decisionBudget
        let date = now()
        let fetchContent = contentSource
        async let evidence = gatherEvidence(for: url)
        async let fetched: RoutingFeatures.Content? = Self.first({ await fetchContent?(url, date) }, orAfter: decisionBudget, fallback: nil)
        let (gathered, content) = await (evidence, fetched)
        guard let browser else {
            let empty = RoutingExample(features: [], salt: 0, spaces: [])
            return Judgement(url: url, decision: .init(spaceID: origin, routed: false, domain: nil, probabilities: [:], support: 0, anchored: false, uncertain: false), example: empty)
        }
        var example = router.example(url: url, content: content, source: source, date: date, state: browser.state, evidence: gathered)
        var decision = router.decide(example, url: url, state: browser.state, current: origin)
        var advisorPick: UUID?
        let remaining = deadline - clock.now
        if let advisor, let content, content.hasText, router.isEnabled, router.isUncertain(decision), browser.state.spaces.count > 1,
           remaining > .milliseconds(300), let domain = decision.domain {
            let spaces = browser.state.spaces
            let item = RoutingAdvisorItem(site: domain, title: content.title, channel: content.channelName, eventTitle: content.event?.title,
                                          eventNotes: content.event?.notes, sourceApp: source.flatMap(Self.appName(bundleID:)))
            let summaries = spaces.map { advisorSummary($0, in: browser.state) }
            let index = await Self.first({ await advisor.pick(item, spaces: summaries) }, orAfter: remaining, fallback: nil)
            if let index, spaces.indices.contains(index), let current = self.browser {
                advisorPick = spaces[index].id
                example = router.example(url: url, content: content, source: source, date: date, state: current.state,
                                         evidence: gathered, advisorPick: advisorPick)
                decision = router.decide(example, url: url, state: current.state, current: origin)
            }
        }
        return Judgement(url: url, decision: decision, example: example, advisorPick: advisorPick)
    }

    /// Apple Intelligence に渡す Space の様子：名前と、いま開いているものの題名（保存したものは使わない）
    private func advisorSummary(_ space: Space, in state: BrowserState) -> RoutingAdvisorSpace {
        let tabs = space.pinned.flatMap(\.allTabs) + space.tabs
        var examples: [String] = []
        for tab in tabs where !isPrivateTab(tab.id) {
            let title = (tab.customTitle ?? tab.title).trimmingCharacters(in: .whitespaces)
            let label = title.isEmpty ? (SpaceRouter.domain(of: tab.url) ?? "") : String(title.prefix(60))
            if !label.isEmpty, !examples.contains(label) { examples.append(label) }
            if examples.count == 10 { break }
        }
        return RoutingAdvisorSpace(name: space.name, profile: state.profile(space.profileID)?.name ?? "", examples: examples)
    }

    private static func appName(bundleID: String) -> String? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID).map { $0.deletingPathExtension().lastPathComponent }
    }

    // MARK: 材料

    func gatherEvidence(for url: URL) async -> SpaceRouter.Evidence {
        guard let browser, runtime != nil, let domain = SpaceRouter.domain(of: url) else { return .init() }
        let profiles = browser.state.profiles.map(\.id)
        // プロファイルが 1 つなら、アカウントの手がかりで Space は分けられない
        guard profiles.count > 1 else { return .init() }
        var evidence = credentialEvidence(domain: domain)
        let date = now()
        // Cookie を待つのは上限まで（リンクを開くのを遅らせない）。間に合わなければ Cookie の手がかりなしとする
        let cookies = cookieSource
        let fetch: @MainActor () async -> Set<UUID> = {
            var found: Set<UUID> = []
            for profile in profiles where SpaceRouter.hasSessionCookie(await cookies(profile), domain: domain, now: date) {
                found.insert(profile)
            }
            return found
        }
        evidence.cookieProfiles = await Self.first(fetch, orAfter: cookieTimeout, fallback: [])
        return evidence
    }

    /// 保存したパスワード・パスキーのあるプロファイル（すぐ分かる）
    private func credentialEvidence(domain: String) -> SpaceRouter.Evidence {
        guard let browser, let runtime, browser.state.profiles.count > 1 else { return .init() }
        var evidence = SpaceRouter.Evidence()
        for entry in runtime.passwords.store.entries where SpaceRouter.domain(ofHost: PasswordOrigin(entry.origin)?.host ?? "") == domain {
            evidence.credentialProfiles.insert(entry.profileID)
        }
        for record in runtime.passkeys.store.records where SpaceRouter.domain(ofHost: record.rpID) == domain {
            evidence.credentialProfiles.insert(record.profileID)
        }
        return evidence
    }

    // MARK: 部品

    /// `body` の答えか、`timeout` が過ぎたら `fallback` の、先に来たほう
    static func first<T: Sendable>(_ body: @escaping @MainActor () async -> T, orAfter timeout: Duration, fallback: T) async -> T {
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
