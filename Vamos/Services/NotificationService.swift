import AppKit
import UserNotifications
import WebKit
import os

/// 通知（F-14、9.8）。ページの差し替えた `Notification` から `vamosNotify` で依頼を受け、macOS の通知として出す。
/// サイトの許可はプロファイルとオリジンの組ごとに、タブの中で聞いて保存する（9.9。カメラ・マイクと同じ）。
/// macOS の許可は、利用者が最初にサイトの通知を許したときに求める（起動時には求めない）
@MainActor
final class NotificationService: NSObject, WKScriptMessageHandlerWithReply {
    /// 出した通知の持ち主（押されたときに戻る先）
    struct Delivered: Equatable {
        var tabID: UUID
        var pageID: String
    }

    private let browser: Browser
    /// 確認の画面を出す相手（表示中のタブ）と、押された通知のタブを出して `onclick` を呼ぶ処理
    var promptHost: ((UUID) -> TabView?)?
    var webViewForTab: ((UUID) -> WKWebView?)?
    var onActivateTab: ((UUID) -> Void)?
    private var delivered: [String: Delivered] = [:]
    /// macOS で切られている案内は、起動ごとに 1 回だけ（通知のたびに出さない）
    private var explainedThisLaunch = false
    private let center: NotificationPosting?
    private let logger = Logger(subsystem: "Vamos", category: "Notifications")
    /// 1 つのタブが 10 秒に出せる通知は 5 件まで（N-03 (6)）
    static let rateLimit = 5
    static let rateWindow: TimeInterval = 10
    private var recentShows: [UUID: [Date]] = [:]
    /// 答えを待っている許可の確認（プロファイルとオリジンの組ごとに 1 つ）。同じ組の依頼は、この答えを待って同じ答えを返す（9.8）
    private var pendingRequests: [String: Task<String, Never>] = [:]
    /// 今の時刻（テストで進める）
    var now: () -> Date = { Date() }

    /// - Parameter center: macOS の通知センター。`nil` なら出さない（UI テスト）。単体テストでは偽物を渡す
    init(browser: Browser, center: NotificationPosting? = StateStore.isUITest ? nil : SystemNotificationCenter(.current())) {
        self.browser = browser
        self.center = center
        super.init()
        (center as? SystemNotificationCenter)?.center.delegate = self
        // 閉じたタブの記録は捨てる（ページが close を呼ばないと、出した通知の数だけ増え続ける）。
        // 出した通知そのものは通知センターに残す（押すと、タブがなければ何もしない）
        browser.onTabsRemoved { [weak self] ids in self?.tabsRemoved(ids) }
    }

    /// 閉じたタブの、出した通知の持ち主と、数の記録を捨てる
    func tabsRemoved(_ ids: [UUID]) {
        let gone = Set(ids)
        recentShows = recentShows.filter { !gone.contains($0.key) }
        delivered = delivered.filter { !gone.contains($0.value.tabID) }
    }

    // MARK: ページからの依頼

    nonisolated func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                                           replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        MainActor.assumeIsolated {
            let frame = message.frameInfo
            let tabID = (message.webView as? VamosWebView)?.tabID
            // 本物のクリック・キーのすぐあとの依頼か（許可の確認は、利用者の操作によるものだけ出す。9.8）
            let userActivated = (message.webView as? VamosWebView)?.recentUserAction() != nil
            let origin = Self.originText(frame.securityOrigin)
            let body = message.body as? [String: Any] ?? [:]
            Task { @MainActor in
                let reply = await self.handle(body, isMainFrame: frame.isMainFrame, tabID: tabID, origin: origin, host: frame.securityOrigin.host,
                                              userActivated: userActivated)
                replyHandler(reply, nil)
            }
        }
    }

    /// - Parameter userActivated: 本物の操作（クリック・キー）から `VamosWebView.userActionWindow` 秒のうちの依頼か。ページからの依頼は
    ///   受け口（`userContentController`）が WebView の操作の時刻から決める。直接呼ぶのはテストだけ
    func handle(_ body: [String: Any], isMainFrame: Bool, tabID: UUID?, origin: String?, host: String, userActivated: Bool = true) async -> Any {
        guard isMainFrame, let tabID, let origin, let profileID = browser.state.profileID(ofTab: tabID) else {
            return body["type"] as? String == "show" ? false : "denied"
        }
        switch body["type"] as? String {
        case "state":
            return Self.pageValue(browser.permission(profileID: profileID, origin: origin, kinds: [.notifications]))
        case "request":
            return await request(tabID: tabID, profileID: profileID, origin: origin, userActivated: userActivated)
        case "show":
            guard browser.permission(profileID: profileID, origin: origin, kinds: [.notifications]) == .allow,
                  let id = body["id"] as? String, let title = body["title"] as? String,
                  admit(tabID: tabID) else { return false }
            return await show(tabID: tabID, pageID: id, origin: origin, host: host, title: title,
                              body: body["body"] as? String ?? "", tag: body["tag"] as? String ?? "", silent: body["silent"] as? Bool ?? false)
        case "close":
            if let id = body["id"] as? String {
                let keys = delivered.filter { $0.value == Delivered(tabID: tabID, pageID: id) }.map(\.key)
                center?.remove(keys)
                keys.forEach { delivered[$0] = nil }
            }
            return true
        default:
            return "denied"
        }
    }

    /// ページの `Notification.permission` の値
    static func pageValue(_ answer: Browser.PermissionAnswer) -> String {
        switch answer {
        case .allow: "granted"
        case .deny: "denied"
        case .ask: "default"
        }
    }

    /// 10 秒に 5 件までなら数えて通す（多すぎる分は出さず、ページには失敗を返す）
    private func admit(tabID: UUID) -> Bool {
        let now = now()
        // 窓を過ぎた記録は、ほかのタブの分も捨てる（数えるのは 10 秒の窓の中だけ。空の記録を残さない）
        recentShows = recentShows.compactMapValues { times in
            let kept = times.filter { now.timeIntervalSince($0) < Self.rateWindow }
            return kept.isEmpty ? nil : kept
        }
        var recent = recentShows[tabID, default: []]
        guard recent.count < Self.rateLimit else { return false }
        recent.append(now)
        recentShows[tabID] = recent
        return true
    }

    /// 保存した決定があればそれを返す。なければ表示中のタブで聞く（裏のタブからは聞かずに default を返す）。
    /// 聞くのは利用者の操作（クリック・キー）のすぐあとの依頼だけ（Safari と同じ。読み込んだだけのページは確認を出せない）。
    /// 同じプロファイルとオリジンの依頼が重なったら、確認は 1 つだけ出し、その答えをすべてに返す。「許可しない」はプロファイルとオリジンの組ごとに
    /// 保存し、次からは聞かずに denied を返す（9.8）
    private func request(tabID: UUID, profileID: UUID, origin: String, userActivated: Bool) async -> String {
        let stored = browser.permission(profileID: profileID, origin: origin, kinds: [.notifications])
        if stored == .deny { return "denied" }
        let key = "\(profileID.uuidString)|\(origin)"
        if stored != .allow, let pending = pendingRequests[key] { return await pending.value }
        guard stored == .allow || userActivated else { return "default" }
        let task = Task { await self.ask(tabID: tabID, profileID: profileID, origin: origin) }
        if stored != .allow { pendingRequests[key] = task }
        let answer = await task.value
        if pendingRequests[key] == task { pendingRequests[key] = nil }
        return answer
    }

    private func ask(tabID: UUID, profileID: UUID, origin: String) async -> String {
        let stored = browser.permission(profileID: profileID, origin: origin, kinds: [.notifications])
        if stored == .deny { return "denied" }
        if stored == .allow {
            // サイトは許可済み。macOS 側で切られていたら、表示中のタブで案内する
            if await authorizeSystem() { return "granted" }
            if browser.isDisplayed(tabID), let view = promptHost?(tabID) { await explainSystemDenied(view, origin: origin) }
            return "default"
        }
        guard browser.isDisplayed(tabID), let view = promptHost?(tabID) else { return "default" }
        let answer = await view.ask(.init(
            origin: origin,
            message: String(localized: "通知を出す許可を求めています。\n許可すると、タブが裏にあっても macOS の通知として届きます。"),
            buttons: [String(localized: "許可しない"), String(localized: "許可")],
            cancelIndex: 0
        ))
        guard let button = answer.button else { return "default" }
        let allowed = button == 1
        browser.setPermission(profileID: profileID, origin: origin, kinds: [.notifications], decision: allowed ? .allow : .deny)
        guard allowed else { return "denied" }
        // macOS の許可（初回だけ macOS が聞く）。得られなければ、サイトの決定は保存したまま、ページには default を返す
        if await authorizeSystem() { return "granted" }
        await explainSystemDenied(view, origin: origin)
        return "default"
    }

    /// macOS の設定で Vamos の通知が切られている（一度断ると macOS はもう聞かない）。黙って失敗させず、設定の場所を示す
    private func explainSystemDenied(_ view: TabView, origin: String) async {
        let answer = await view.ask(.init(
            origin: origin,
            message: String(localized: "macOS の設定で、Vamos の通知が切られています。\n「システム設定」の「通知」で Vamos の「通知を許可」を入れると届きます。"),
            buttons: [String(localized: "閉じる"), String(localized: "設定を開く")],
            cancelIndex: 0
        ))
        if answer.button == 1, let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(Bundle.main.bundleIdentifier ?? "com.reticlab.vamos")") {
            NSWorkspace.shared.open(url)
        }
    }

    private func authorizeSystem() async -> Bool {
        await center?.authorize() ?? false
    }

    private func show(tabID: UUID, pageID: String, origin: String, host: String, title: String, body: String, tag: String, silent: Bool) async -> Bool {
        guard let center else { return false }
        guard await authorizeSystem() else {
            if browser.isDisplayed(tabID), !explainedThisLaunch, let view = promptHost?(tabID) {
                explainedThisLaunch = true
                await explainSystemDenied(view, origin: origin)
            }
            return false
        }
        let content = UNMutableNotificationContent()
        content.title = String(title.prefix(200))
        // 副題にサイトのホスト名（どのサイトからか分かるように。N-04）
        content.subtitle = host
        content.body = String(body.prefix(1000))
        if !silent { content.sound = .default }
        content.threadIdentifier = origin
        // 同じ tag は置き換える
        let identifier = Self.identifier(tabID: tabID, origin: origin, tag: tag, pageID: pageID)
        content.userInfo = ["tabID": tabID.uuidString, "pageID": pageID]
        delivered[identifier] = Delivered(tabID: tabID, pageID: pageID)
        do {
            try await center.post(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
            return true
        } catch {
            delivered[identifier] = nil
            logger.error("通知を出せない：\(String(describing: error), privacy: .public)")
            return false
        }
    }

    /// 同じタブ・オリジン・tag の通知は同じ識別子にして置き換える。tag がなければ毎回別にする
    nonisolated static func identifier(tabID: UUID, origin: String, tag: String, pageID: String) -> String {
        tag.isEmpty ? "\(tabID.uuidString)|\(pageID)" : "\(tabID.uuidString)|\(origin)|tag:\(tag)"
    }

    static func originText(_ origin: WKSecurityOrigin) -> String? {
        originText(scheme: origin.protocol, host: origin.host, port: origin.port)
    }

    /// 一番上の枠の https（または localhost）だけ（N-03 (2)）。http のサイトからは受け付けない
    nonisolated static func originText(scheme: String, host: String, port: Int) -> String? {
        let scheme = scheme.lowercased()
        let isLocal = host == "localhost" || host.hasSuffix(".localhost")
        guard scheme == "https" || (scheme == "http" && isLocal), !host.isEmpty else { return nil }
        return "\(scheme)://\(host)\(port == 0 ? "" : ":\(port)")"
    }

    // MARK: 押されたとき

    private func activate(tabID: UUID, pageID: String) {
        guard browser.state.tab(tabID) != nil else { return }
        onActivateTab?(tabID)
        // 読み込み済みのままなら、ページの onclick を呼ぶ（アンロードされていたら、開き直すだけ）
        let script = "window.__vamosNotificationClicked && window.__vamosNotificationClicked(\(Self.jsString(pageID)))"
        webViewForTab?(tabID)?.evaluateJavaScript(script, in: nil, in: .page) { _ in }
    }

    nonisolated static func jsString(_ value: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [value])) ?? Data("[\"\"]".utf8)
        return String(decoding: data.dropFirst().dropLast(), as: UTF8.self)
    }
}

extension NotificationService: UNUserNotificationCenterDelegate {
    /// アプリが前面にあっても出す（Chrome・Safari と同じ）
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let tab = (info["tabID"] as? String).flatMap(UUID.init(uuidString:)), let pageID = info["pageID"] as? String else { return }
        await MainActor.run { self.activate(tabID: tab, pageID: pageID) }
    }
}

/// macOS の通知センターへの窓口（単体テストでは偽物に差し替え、利用者の通知センターに触れない）
@MainActor
protocol NotificationPosting: AnyObject {
    /// macOS の許可があるか。まだ決めていなければ求める
    func authorize() async -> Bool
    func post(_ request: UNNotificationRequest) async throws
    func remove(_ identifiers: [String])
}

@MainActor
final class SystemNotificationCenter: NotificationPosting {
    let center: UNUserNotificationCenter
    private let logger = Logger(subsystem: "Vamos", category: "Notifications")

    init(_ center: UNUserNotificationCenter) { self.center = center }

    func authorize() async -> Bool {
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional: return true
        case .denied: return false
        default:
            do {
                return try await center.requestAuthorization(options: [.alert, .sound])
            } catch {
                logger.error("macOS の通知の許可を得られない：\(String(describing: error), privacy: .public)")
                return false
            }
        }
    }

    func post(_ request: UNNotificationRequest) async throws {
        try await center.add(request)
    }

    func remove(_ identifiers: [String]) {
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }
}
