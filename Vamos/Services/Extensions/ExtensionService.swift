import AppKit
import WebKit
import os

/// 拡張機能の WebKit の窓口（拡張機能の設計書 4 章）。プロファイルごとの WKWebExtensionController、拡張機能ごとの文脈、権限、委譲先。
/// ふだんのセッションに 1 つ。プライベートのセッションは持たない（6.6）
@MainActor
final class ExtensionService: NSObject {
    let store: ExtensionStore
    private let browser: Browser
    /// Web 表示とタブの操作（AppSession がつなぐ）
    weak var runtime: TabRuntime?
    /// ウインドウ（アプリがつなぐ。テストでは nil）
    weak var windows: WindowManager?
    /// そのプロファイルのデータストア（コントローラの既定にする）
    var dataStore: ((UUID) -> WKWebsiteDataStore)?
    /// 読み込んだ拡張機能（記録の ID ごと）
    private(set) var loaded: [UUID: WKWebExtension] = [:]
    /// 読み込めなかったわけ（記録の ID ごと）
    private(set) var loadErrors: [UUID: String] = [:]
    private var controllers: [UUID: WKWebExtensionController] = [:]
    private var contexts: [UUID: [UUID: WKWebExtensionContext]] = [:]
    private var tabAdapters: [UUID: ExtensionTab] = [:]
    private var windowAdapters: [UUID: ExtensionWindow] = [:]
    private var pageWindows: [String: NSWindow] = [:]
    private var pageNavigations: [String: ExtensionPageNavigation] = [:]
    /// 拡張機能ごとの、利用者の最後の操作（ボタン・一覧の行・ポップアップの中のクリック）。あとからの権限の依頼はこの直後だけ尋ねる（6.5）
    private var lastUserAction: [ObjectIdentifier: Date] = [:]
    /// 権限を尋ねている拡張機能（1 つの拡張機能で 1 度に 1 つ）
    private var pendingPrompts: Set<ObjectIdentifier> = []
    private var popupMonitor: Any?
    /// 次のポップアップを出す位置（押したボタン）
    weak var popupAnchor: NSView?
    /// 出しているポップアップ（出している間は hover の URL バーを隠さない）
    private weak var shownPopover: NSPopover?
    private weak var shownPopoverContext: WKWebExtensionContext?
    private var popoverCloseObserver: (any NSObjectProtocol)?
    var isPopupShown: Bool { shownPopover?.isShown == true }
    /// 拡張機能の一覧・ボタン・管理の画面を描き直す
    var onChange: (() -> Void)?
    /// 権限の確認を出す先（なければ前面のウインドウ）
    var promptWindow: () -> NSWindow? = { NSApp.keyWindow ?? NSApp.mainWindow }
    var now: () -> Date = Date.init
    static let gestureWindow: TimeInterval = 5
    private let logger = Logger(subsystem: "Vamos", category: "Extensions")

    /// 控えや空の状態から始めた：今ないプロファイルの拡張機能を消さない（AppSession の keepsOrphans）
    let keepsOrphans: Bool
    /// 拡張機能のページのウインドウの、閉じたときの知らせの登録
    private var pageObservers: [String: any NSObjectProtocol] = [:]
    /// 拡張機能に開いたと知らせたタブ（同じタブを 2 度知らせない）
    private var openedTabs: Set<UUID> = []
    /// 動作のアイコンの写し（描くたびに作り直さない）。動作が変わったら捨てる
    private var iconCache: [ObjectIdentifier: (owner: AnyObject, image: NSImage?)] = [:]

    init(store: ExtensionStore, browser: Browser, keepsOrphans: Bool = false) {
        self.store = store
        self.browser = browser
        self.keepsOrphans = keepsOrphans
        super.init()
        store.reconcile(profiles: browser.state.profiles.map(\.id), dropsMissing: !keepsOrphans)
    }

    var browserState: BrowserState { browser.state }

    // MARK: - 起動と読み込み（7.2）

    /// 記録の拡張機能をすべて読み、作ってあるコントローラに読み込む
    func start() async {
        for record in store.records { await loadExtension(record.id) }
        syncAll()
        reloadPagesStartedBeforeExtensions()
    }

    /// 起動のときに拡張機能より先に読み込み始めたページ：差し込むものがあれば、読み直して効かせる（広告ブロックの拡張機能など）
    private func reloadPagesStartedBeforeExtensions() {
        guard let runtime else { return }
        for (profileID, current) in contexts where !current.isEmpty {
            for tab in runtime.loadedTabIDs where browser.state.profileID(ofTab: tab) == profileID {
                guard let webView = runtime.webView(for: tab), let url = webView.url, URLSchemePolicy.kind(of: url) == .web,
                      current.values.contains(where: { $0.hasInjectedContent(for: url) || $0.webExtension.hasContentModificationRules }) else { continue }
                webView.reload()
            }
        }
    }

    @discardableResult
    private func loadExtension(_ id: UUID) async -> WKWebExtension? {
        do {
            let ext = try await WKWebExtension(resourceBaseURL: store.folder(of: id))
            loaded[id] = ext
            loadErrors[id] = nil
            return ext
        } catch {
            loaded[id] = nil
            loadErrors[id] = error.localizedDescription
            logger.error("拡張機能を読めない：\(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// そのプロファイルのコントローラ。Web 表示を作るときに付ける（なければ作る）
    func controller(for profileID: UUID) -> WKWebExtensionController? {
        if let controller = controllers[profileID] { return controller }
        guard let profile = browser.state.profile(profileID) else { return nil }
        let configuration = WKWebExtensionController.Configuration(identifier: profile.dataStoreID)
        if let store = dataStore?(profileID) { configuration.defaultWebsiteDataStore = store }
        let controller = WKWebExtensionController(configuration: configuration)
        controller.delegate = self
        controllers[profileID] = controller
        sync(profileID)
        return controller
    }

    func syncAll() {
        store.reconcile(profiles: browser.state.profiles.map(\.id), dropsMissing: !keepsOrphans)
        for profileID in Array(controllers.keys) {
            if browser.state.profile(profileID) == nil { dropController(profileID) } else { sync(profileID) }
        }
        onChange?()
    }

    /// 記録に合わせて、そのプロファイルの文脈を読み込む・外す・権限を当て直す
    private func sync(_ profileID: UUID) {
        guard let controller = controllers[profileID] else { return }
        var current = contexts[profileID] ?? [:]
        for (id, context) in current where store.record(id)?.isEnabled(in: profileID) != true || loaded[id] == nil {
            unload(context, from: controller)
            current[id] = nil
        }
        for record in store.records where record.isEnabled(in: profileID) {
            guard let ext = loaded[record.id] else { continue }
            if let context = current[record.id] {
                if context.webExtension !== ext {
                    // 読み込み直した（7.4）：入れ替える
                    unload(context, from: controller)
                    current[record.id] = nil
                } else {
                    applyGrants(context, record: record, profileID: profileID)
                    continue
                }
            }
            let context = WKWebExtensionContext(for: ext)
            context.uniqueIdentifier = record.id.uuidString
            context.baseURL = Self.baseURL(record.id)
            applyGrants(context, record: record, profileID: profileID)
            do {
                try controller.load(context)
                current[record.id] = context
            } catch {
                loadErrors[record.id] = error.localizedDescription
                logger.error("拡張機能を読み込めない：\(error.localizedDescription, privacy: .public)")
            }
        }
        contexts[profileID] = current
    }

    nonisolated static func baseURL(_ id: UUID) -> URL {
        URL(string: "webkit-extension://\(id.uuidString.lowercased())/")!
    }

    /// 入れるときに許した権限とサイト（6.2）。「押したときだけ」はサイトの許可を外す（6.3）。プライベートは許さない（6.6）
    private func applyGrants(_ context: WKWebExtensionContext, record: ExtensionRecord, profileID: UUID) {
        var permissions: [WKWebExtension.Permission: Date] = [:]
        for name in record.grantedPermissions { permissions[WKWebExtension.Permission(rawValue: name)] = .distantFuture }
        var patterns: [WKWebExtension.MatchPattern: Date] = [:]
        if record.settings(for: profileID)?.siteAccess != .onClick {
            for string in record.grantedHosts {
                if let pattern = try? WKWebExtension.MatchPattern(string: string) { patterns[pattern] = .distantFuture }
            }
        }
        if context.grantedPermissions.keys.map(\.rawValue).sorted() != permissions.keys.map(\.rawValue).sorted() {
            context.grantedPermissions = permissions
        }
        if Set(context.grantedPermissionMatchPatterns.keys.map(\.string)) != Set(patterns.keys.map(\.string)) {
            context.grantedPermissionMatchPatterns = patterns
        }
        context.hasAccessToPrivateData = false
        context.isInspectable = browser.state.settings.webInspector
        context.inspectionName = record.name
    }

    private func dropController(_ profileID: UUID) {
        guard let controller = controllers.removeValue(forKey: profileID) else { return }
        for context in (contexts.removeValue(forKey: profileID) ?? [:]).values { unload(context, from: controller) }
    }

    /// 文脈を外す。その文脈のページのウインドウとポップアップも閉じ、操作の記録を捨てる
    private func unload(_ context: WKWebExtensionContext, from controller: WKWebExtensionController) {
        let prefix = Self.pageKeyPrefix(context)
        for (key, window) in pageWindows where key.hasPrefix(prefix) { window.close() }
        if let popover = shownPopover, shownPopoverContext === context { popover.close() }
        lastUserAction[ObjectIdentifier(context)] = nil
        iconCache = iconCache.filter { $0.value.owner !== context }
        try? controller.unload(context)
    }

    /// プロファイルを消す直前（データストアを消す前）：そのプロファイルのコントローラを手放す（データストアを使っていると消せない）
    func detach(_ profileID: UUID) {
        dropController(profileID)
    }

    /// 文脈の持ち主のプロファイル
    func profileID(of context: WKWebExtensionContext) -> UUID? {
        controllers.first { $0.value === context.webExtensionController }?.key
    }

    /// そのタブが、その文脈のプロファイルのものか（ほかのプロファイルのタブは見せない・触らせない）
    func belongs(_ tab: UUID, to context: WKWebExtensionContext) -> Bool {
        guard let profileID = profileID(of: context) else { return false }
        return browser.state.profileID(ofTab: tab) == profileID
    }

    /// そのプロファイルで読み込んでいる文脈（ボタンと一覧に使う）
    func contexts(for profileID: UUID) -> [(record: ExtensionRecord, context: WKWebExtensionContext)] {
        let current = contexts[profileID] ?? [:]
        return store.records.compactMap { record in current[record.id].map { (record, $0) } }
    }

    func context(_ id: UUID, profileID: UUID) -> WKWebExtensionContext? { contexts[profileID]?[id] }

    // MARK: - 入れる（7.1）

    /// 入れる前の確認に出すもの
    struct Candidate {
        let staging: URL
        let webExtension: WKWebExtension
        let source: ExtensionRecord.Source
        /// 読み込み直し（7.4）なら置き換える記録
        let replacing: UUID?
    }

    enum InstallError: Error, LocalizedError {
        case store(ExtensionStore.Failure)
        case invalid(String)

        var errorDescription: String? {
            switch self {
            case .store(let failure): ExtensionStore.message(failure)
            case .invalid(let message): message
            }
        }
    }

    /// 写して確かめ、WebKit で読む。確認を出す前に呼ぶ
    func prepare(folder: URL, source: ExtensionRecord.Source, replacing: UUID? = nil) async throws -> Candidate {
        let directory = store.directory
        let staging: URL
        do {
            staging = try await Task.detached { try ExtensionStore.stage(folder, into: directory) }.value
        } catch let failure as ExtensionStore.Failure {
            throw InstallError.store(failure)
        }
        do {
            let ext = try await WKWebExtension(resourceBaseURL: staging)
            return Candidate(staging: staging, webExtension: ext, source: source, replacing: replacing)
        } catch {
            ExtensionStore.discard(staging: staging)
            throw InstallError.invalid(String(localized: "拡張機能として読めません：\(error.localizedDescription)"))
        }
    }

    func cancel(_ candidate: Candidate) {
        ExtensionStore.discard(staging: candidate.staging)
    }

    /// 確認で「入れる」を押した：記録に足し、選んだプロファイルで読み込む。記録の ID を返す
    @discardableResult
    func install(_ candidate: Candidate, scope: ExtensionRecord.Scope, profiles: [UUID]) async throws -> UUID {
        let ext = candidate.webExtension
        let all = browser.state.profiles.map(\.id)
        let chosen = scope == .all ? all : profiles.filter(all.contains)
        let date = now()
        var record: ExtensionRecord
        if let id = candidate.replacing, let old = store.record(id) {
            record = old
            record.name = ext.displayName ?? old.name
            record.version = ext.displayVersion ?? ext.version ?? old.version
            // 増えた権限は、確認で利用者が見て許した（7.4）
            record.grantedPermissions = Array(Set(old.grantedPermissions).union(ext.requestedPermissions.map(\.rawValue))).sorted()
            record.grantedHosts = Array(Set(old.grantedHosts).union(ext.requestedPermissionMatchPatterns.map(\.string))).sorted()
            record.source = candidate.source
        } else {
            record = ExtensionRecord(
                id: UUID(), name: ext.displayName ?? candidate.staging.lastPathComponent, version: ext.displayVersion ?? ext.version ?? "",
                source: candidate.source, installedAt: date,
                grantedPermissions: ext.requestedPermissions.map(\.rawValue).sorted(),
                grantedHosts: ext.requestedPermissionMatchPatterns.map(\.string).sorted(),
                scope: scope, profiles: Dictionary(uniqueKeysWithValues: chosen.map { ($0.uuidString, ExtensionRecord.ProfileSettings(addedAt: date)) })
            )
        }
        do {
            try store.commit(staging: candidate.staging, record: record)
        } catch let failure as ExtensionStore.Failure {
            throw InstallError.store(failure)
        }
        // 置いた先から読み直す（WKWebExtension は読んだ場所を指す）
        await loadExtension(record.id)
        if candidate.replacing == nil {
            store.setProfiles(record.id, scope: scope, selected: chosen, allProfiles: all)
        }
        syncAll()
        return record.id
    }

    // MARK: - オン・オフ・外す・使うプロファイル（7.3、3.4）

    func setEnabled(_ id: UUID, _ enabled: Bool, profileID: UUID) {
        store.update(id) { $0.profiles[profileID.uuidString]?.enabled = enabled }
        sync(profileID)
        onChange?()
    }

    func setPinned(_ id: UUID, _ pinned: Bool, profileID: UUID) {
        store.update(id) { $0.profiles[profileID.uuidString]?.pinned = pinned }
        onChange?()
    }

    func setSiteAccess(_ id: UUID, _ access: ExtensionRecord.SiteAccess, profileID: UUID) {
        store.update(id) { $0.profiles[profileID.uuidString]?.siteAccess = access }
        sync(profileID)
        onChange?()
    }

    /// そのプロファイルから外す。そのプロファイルでの保存したデータも消す
    func remove(_ id: UUID, from profileID: UUID) async {
        // 先に記録から外して文脈を外す（データを消している間に読み込み直さない）
        store.remove(id, from: profileID)
        if store.record(id) == nil { loaded[id] = nil; loadErrors[id] = nil }
        if let controller = controllers[profileID], let context = contexts[profileID]?[id] {
            unload(context, from: controller)
            contexts[profileID]?[id] = nil
        }
        await removeData(id, profileID: profileID)
        onChange?()
    }

    func setProfiles(_ id: UUID, scope: ExtensionRecord.Scope, selected: [UUID]) async {
        let removed = store.setProfiles(id, scope: scope, selected: selected, allProfiles: browser.state.profiles.map(\.id))
        for profileID in removed {
            if let controller = controllers[profileID], let context = contexts[profileID]?[id] {
                unload(context, from: controller)
                contexts[profileID]?[id] = nil
            }
            await removeData(id, profileID: profileID)
        }
        if store.record(id) == nil { loaded[id] = nil; loadErrors[id] = nil }
        syncAll()
    }

    /// プロファイルを消した：そのコントローラを外してデータを消す（7.5）
    /// プロファイルを消した：そのコントローラを外し、記録から外して、データを消す（7.5）。
    /// 入れていた拡張機能は呼ぶ側が先に（同期で）求めておく（待っている間に記録が変わっても、消し漏らさない）
    func profileRemoved(_ profileID: UUID, dataStoreID: UUID?, installed ids: [UUID]) async {
        dropController(profileID)
        for id in ids {
            store.remove(id, from: profileID)
            if store.record(id) == nil { loaded[id] = nil; loadErrors[id] = nil }
        }
        // プロファイルはもう状態にないので、データストアの ID から作ったコントローラで消す（読み込みはしない）
        if let dataStoreID {
            let controller = WKWebExtensionController(configuration: .init(identifier: dataStoreID))
            for id in ids { await removeData(id, controller: controller) }
        }
        syncAll()
    }

    /// そのプロファイルでの、その拡張機能の保存したデータを消す。読み込んでいるコントローラがなければ、読み込まない写しで消す
    private func removeData(_ id: UUID, profileID: UUID) async {
        let controller = controllers[profileID]
            ?? browser.state.profile(profileID).map { WKWebExtensionController(configuration: .init(identifier: $0.dataStoreID)) }
        guard let controller else { return }
        await removeData(id, controller: controller)
    }

    private func removeData(_ id: UUID, controller: WKWebExtensionController) async {
        let types = WKWebExtensionController.allExtensionDataTypes
        let records = await withCheckedContinuation { c in controller.fetchDataRecords(ofTypes: types) { c.resume(returning: $0) } }
        let mine = records.filter { $0.uniqueIdentifier == id.uuidString }
        guard !mine.isEmpty else { return }
        await withCheckedContinuation { c in controller.removeData(ofTypes: types, from: mine) { c.resume() } }
    }

    /// Web インスペクタの設定を、読み込んでいる文脈にも当てる
    func applyInspectable() {
        let on = browser.state.settings.webInspector
        for current in contexts.values { for context in current.values where context.isInspectable != on { context.isInspectable = on } }
    }

    /// 動作のアイコン（16pt）。描くたびに作らないよう写しておく
    func icon(_ action: WKWebExtension.Action?, context: WKWebExtensionContext) -> NSImage? {
        let size = CGSize(width: 16, height: 16)
        let owner: AnyObject = action ?? context
        let key = ObjectIdentifier(owner)
        if let cached = iconCache[key], cached.owner === owner { return cached.image }
        let image = action?.icon(for: size) ?? context.webExtension.icon(for: size)
        if iconCache.count > 500 { iconCache.removeAll() }
        iconCache[key] = (owner, image)
        return image
    }

    // MARK: - 動作（ボタン・一覧。9.1）

    /// 拡張機能の動作を走らせる。ポップアップがあれば `anchor` の下に出す
    func performAction(_ id: UUID, tab tabID: UUID?, anchor: NSView?) {
        guard let tabID, let profileID = browser.state.profileID(ofTab: tabID), let context = contexts[profileID]?[id] else { return }
        let tab = self.tab(tabID)
        popupAnchor = anchor
        noteUserAction(context)
        context.userGesturePerformed(in: tab)
        context.performAction(for: tab)
    }

    func action(_ id: UUID, tab tabID: UUID?) -> WKWebExtension.Action? {
        guard let tabID, let profileID = browser.state.profileID(ofTab: tabID), let context = contexts[profileID]?[id] else { return nil }
        return context.action(for: tab(tabID))
    }

    /// そのタブのページで動いているか（許可があり、差し込みがある。一覧の「このサイトで動いているもの」）
    func isActive(_ id: UUID, tab tabID: UUID?) -> Bool {
        guard let tabID, let profileID = browser.state.profileID(ofTab: tabID), let context = contexts[profileID]?[id],
              let url = webView(of: tabID)?.url ?? browser.state.tab(tabID)?.url else { return false }
        return context.hasAccess(to: url, in: tab(tabID)) && (context.hasInjectedContent(for: url) || context.webExtension.hasContentModificationRules)
    }

    func openOptions(_ id: UUID, profileID: UUID) {
        guard let context = contexts[profileID]?[id], let url = context.optionsPageURL else { return }
        showExtensionPage(url, context: context)
    }

    private func noteUserAction(_ context: WKWebExtensionContext) {
        lastUserAction[ObjectIdentifier(context)] = now()
    }

    // MARK: - タブとウインドウ（8 章）

    func tab(_ id: UUID) -> ExtensionTab {
        if let tab = tabAdapters[id] { return tab }
        let tab = ExtensionTab(id: id, service: self)
        tabAdapters[id] = tab
        return tab
    }

    private func windowAdapter(_ id: UUID) -> ExtensionWindow {
        if let window = windowAdapters[id] { return window }
        let window = ExtensionWindow(id: id, service: self)
        windowAdapters[id] = window
        return window
    }

    private var normalControllers: [MainWindowController] {
        (windows?.controllers ?? []).filter { !$0.isPrivate }
    }

    private func windowController(_ id: UUID) -> MainWindowController? {
        normalControllers.first { $0.windowID == id }
    }

    func nsWindow(_ id: UUID) -> NSWindow? { windowController(id)?.window }

    func tabIDs(inWindow id: UUID) -> [UUID] {
        guard let space = windowController(id)?.model.activeSpace else { return [] }
        return space.pinned.flatMap(\.allTabs).map(\.id) + space.tabs.map(\.id)
    }

    /// その文脈に見せるウインドウのタブ：表示中の Space がその文脈のプロファイルのものでなければ空
    func tabIDs(inWindow id: UUID, for context: WKWebExtensionContext) -> [UUID] {
        guard let profileID = profileID(of: context), windowController(id)?.model.activeSpace.profileID == profileID else { return [] }
        return tabIDs(inWindow: id)
    }

    func selectedTab(inWindow id: UUID) -> UUID? { windowController(id)?.model.selectedTabID }

    func window(containing tab: UUID) -> ExtensionWindow? {
        normalControllers.first { tabIDs(inWindow: $0.windowID).contains(tab) }.map { windowAdapter($0.windowID) }
    }

    func isSelected(_ tab: UUID) -> Bool {
        normalControllers.contains { $0.model.selectedTabID == tab }
    }

    func webView(of tab: UUID) -> VamosWebView? { runtime?.webView(for: tab) }

    func audioState(of tab: UUID) -> PageAudio.State { runtime?.audioState(of: tab) ?? .silent }

    func setMuted(_ muted: Bool, tab: UUID) {
        guard (audioState(of: tab) == .muted) != muted else { return }
        runtime?.toggleMute(tab)
    }

    func activate(_ tab: UUID) { windows?.activateTab(tab) }

    func close(_ tab: UUID) { browser.closeTabWhereShown(tab) }

    /// 拡張機能からの URL の読み込み（8.3）。ブラウザが始めた移動の印を付けずに、そのタブの Web 表示で読む
    func loadFromExtension(_ url: URL, in tab: UUID) -> Bool {
        guard URLSchemePolicy.kind(of: url) == .web, let view = runtime?.view(for: tab) else { return false }
        view.webView.load(URLRequest(url: url))
        return true
    }

    /// そのプロファイルの拡張機能に見せるウインドウ：表示中の Space がそのプロファイルのもの
    private func windows(for context: WKWebExtensionContext) -> [ExtensionWindow] {
        guard let profileID = controllers.first(where: { $0.value === context.webExtensionController })?.key else { return [] }
        return normalControllers.filter { $0.model.activeSpace.profileID == profileID }.map { windowAdapter($0.windowID) }
    }

    // MARK: - 出来事の知らせ（8.2）

    private func controller(ofTab id: UUID) -> WKWebExtensionController? {
        browser.state.profileID(ofTab: id).flatMap { controllers[$0] }
    }

    /// Web 表示を作ったとき。アンロードから戻ったタブは、もう開いたと知らせてあるので知らせない
    func tabOpened(_ id: UUID) {
        guard let controller = controller(ofTab: id), openedTabs.insert(id).inserted else { return }
        controller.didOpenTab(tab(id))
    }

    func tabClosed(_ id: UUID) {
        openedTabs.remove(id)
        if let tab = tabAdapters.removeValue(forKey: id) {
            for controller in controllers.values { controller.didCloseTab(tab, windowIsClosing: false) }
        }
    }

    func tabActivated(_ id: UUID, previous: UUID?) {
        controller(ofTab: id)?.didActivateTab(tab(id), previousActiveTab: previous.map(tab))
    }

    func tabChanged(_ id: UUID, _ properties: WKWebExtension.TabChangedProperties) {
        guard tabAdapters[id] != nil else { return }
        controller(ofTab: id)?.didChangeTabProperties(properties, for: tab(id))
    }

    /// 前に来たウインドウは、そのとき表示しているプロファイルのコントローラにだけ知らせる（ほかには「前のウインドウはない」）
    func windowFocused(_ id: UUID?) {
        let profileID = id.flatMap { windowController($0)?.model.activeSpace.profileID }
        let adapter = id.map(windowAdapter)
        for (owner, controller) in controllers { controller.didFocusWindow(owner == profileID ? adapter : nil) }
    }

    func windowClosed(_ id: UUID) {
        guard let adapter = windowAdapters.removeValue(forKey: id) else { return }
        for controller in controllers.values { controller.didCloseWindow(adapter) }
    }

    // MARK: - 拡張機能のページ（8.4）

    /// ページのウインドウの鍵の頭：プロファイル（コントローラ）と拡張機能ごと
    private static func pageKeyPrefix(_ context: WKWebExtensionContext) -> String {
        let controller = context.webExtensionController.map { "\(ObjectIdentifier($0).hashValue)" } ?? "-"
        return controller + "|" + context.uniqueIdentifier + "|"
    }

    private func showExtensionPage(_ url: URL, context: WKWebExtensionContext) {
        let key = Self.pageKeyPrefix(context) + url.absoluteString
        if let window = pageWindows[key] {
            window.makeKeyAndOrderFront(nil)
            return
        }
        guard let configuration = context.webViewConfiguration else { return }
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 720, height: 560), configuration: configuration)
        webView.isInspectable = browser.state.settings.webInspector
        // 拡張機能のページから外のページへは、この窓では移らない（ふつうのタブで開く。守りと広告ブロックの効く所で）
        let guardian = ExtensionPageNavigation(context: context) { [weak self] url in
            guard let self, let opener = self.windows(for: context).first.flatMap({ self.selectedTab(inWindow: $0.id) }) else { return }
            _ = self.browser.openTab(url: url, origin: .page(opener: opener), select: true)
        }
        webView.navigationDelegate = guardian
        pageNavigations[key] = guardian
        let window = NSWindow(contentRect: webView.frame, styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = context.webExtension.displayName ?? String(localized: "拡張機能")
        window.contentView = webView
        window.isReleasedWhenClosed = false
        window.center()
        webView.load(URLRequest(url: url))
        pageWindows[key] = window
        pageObservers[key] = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pageWindows[key] = nil
                self.pageNavigations[key] = nil
                if let token = self.pageObservers.removeValue(forKey: key) { NotificationCenter.default.removeObserver(token) }
                window?.contentView = nil
            }
        }
        window.makeKeyAndOrderFront(nil)
    }

    // MARK: - ポップアップ

    private func present(_ popover: NSPopover, context: WKWebExtensionContext) {
        func visible(_ view: NSView?) -> NSView? {
            guard let view, view.window?.isVisible == true, !view.isHiddenOrHasHiddenAncestor else { return nil }
            return view
        }
        let front = windows?.frontNormalController
        if let view = visible(popupAnchor) ?? visible(front?.extensionsAnchor) {
            popover.behavior = .transient
            popover.show(relativeTo: view.bounds, of: view, preferredEdge: .maxY)
        } else if let content = front?.window?.contentView {
            // URL バーを隠しているとき：ウインドウの右上から出す
            popover.behavior = .transient
            let y = content.isFlipped ? 8 : content.bounds.maxY - 8
            popover.show(relativeTo: NSRect(x: content.bounds.maxX - 60, y: y, width: 1, height: 1), of: content, preferredEdge: content.isFlipped ? .maxY : .minY)
        } else {
            return
        }
        shownPopover = popover
        shownPopoverContext = context
        // ポップアップの中のクリック・キーを、その拡張機能の操作として覚える（6.5）
        if let monitor = popupMonitor { NSEvent.removeMonitor(monitor) }
        let key = ObjectIdentifier(context)
        popupMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .keyDown]) { [weak self, weak popover] event in
            MainActor.assumeIsolated {
                if let window = popover?.contentViewController?.view.window, event.window === window { self?.lastUserAction[key] = self?.now() }
            }
            return event
        }
        if let token = popoverCloseObserver { NotificationCenter.default.removeObserver(token) }
        popoverCloseObserver = NotificationCenter.default.addObserver(forName: NSPopover.didCloseNotification, object: popover, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let monitor = self.popupMonitor { NSEvent.removeMonitor(monitor) }
                self.popupMonitor = nil
                if let token = self.popoverCloseObserver { NotificationCenter.default.removeObserver(token) }
                self.popoverCloseObserver = nil
            }
        }
    }

    // MARK: - 権限をあとから求められた（6.5）

    private func mayPrompt(_ context: WKWebExtensionContext) -> Bool {
        let key = ObjectIdentifier(context)
        guard !pendingPrompts.contains(key), let last = lastUserAction[key], now().timeIntervalSince(last) <= Self.gestureWindow else { return false }
        return true
    }

    private func ask(_ context: WKWebExtensionContext, lines: [String], _ completion: @escaping (Bool) -> Void) {
        let key = ObjectIdentifier(context)
        pendingPrompts.insert(key)
        let alert = NSAlert()
        alert.messageText = String(localized: "拡張機能「\(Self.safeName(context.webExtension.displayName))」が次を求めています")
        alert.informativeText = lines.map { String(localized: "・\($0)") }.joined(separator: "\n")
        alert.addButton(withTitle: String(localized: "許可しない"))
        alert.addButton(withTitle: String(localized: "許可"))
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            self?.pendingPrompts.remove(key)
            completion(response == .alertSecondButtonReturn)
        }
        if let window = promptWindow() { alert.beginSheetModal(for: window, completionHandler: finish) } else { finish(alert.runModal()) }
    }

    private func record(of context: WKWebExtensionContext) -> ExtensionRecord? {
        UUID(uuidString: context.uniqueIdentifier).flatMap(store.record)
    }

    /// 許した権限・サイトを記録にも足す（次の起動でも渡す）
    private func remember(_ context: WKWebExtensionContext, permissions: [String] = [], hosts: [String] = []) {
        guard let id = UUID(uuidString: context.uniqueIdentifier) else { return }
        store.update(id) { record in
            record.grantedPermissions = Array(Set(record.grantedPermissions).union(permissions)).sorted()
            record.grantedHosts = Array(Set(record.grantedHosts).union(hosts)).sorted()
        }
    }

    // MARK: - 表示

    /// 拡張機能が決めた名前を、確認の画面に出せる形にする（改行・制御文字を除き、40 文字まで）
    static func safeName(_ name: String?) -> String {
        let flat = (name ?? "").unicodeScalars.map { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) ? " " : String($0) }.joined()
        let trimmed = flat.trimmingCharacters(in: .whitespaces)
        return trimmed.count > 40 ? String(trimmed.prefix(40)) + "…" : (trimmed.isEmpty ? "?" : trimmed)
    }

    /// 権限の言い方（6.4）。サイトは先頭に
    static func describe(permissions: [String], hosts: [String]) -> [String] {
        var lines: [String] = []
        if hosts.contains(where: isAllSites) {
            lines.append(String(localized: "すべてのサイトのページを読み、書き換える（入力したパスワードも読めます）"))
        } else if !hosts.isEmpty {
            let names = hosts.map(hostName).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            let shown = L10n.list(Array(names.prefix(6)))
            lines.append(names.count > 6
                ? String(localized: "\(shown) ほか \(names.count - 6) 件のページを読み、書き換える")
                : String(localized: "\(shown) のページを読み、書き換える"))
        }
        var seen = Set<String>()
        for permission in permissions.sorted() {
            let text = describe(permission)
            if seen.insert(text).inserted { lines.append(text) }
        }
        return lines
    }

    static func describe(_ permission: String) -> String {
        switch permission {
        case "storage", "unlimitedStorage": String(localized: "データを保存する")
        case "tabs": String(localized: "開いているタブの URL と題名を見る")
        case "webRequest", "webNavigation": String(localized: "通信・ページの移動を見る")
        case "declarativeNetRequest", "declarativeNetRequestWithHostAccess", "declarativeNetRequestFeedback": String(localized: "通信を止める・書き換える")
        case "scripting": String(localized: "ページにスクリプトを入れる")
        case "cookies": String(localized: "Cookie を読み書きする")
        case "clipboardWrite": String(localized: "クリップボードに書く")
        case "clipboardRead": String(localized: "クリップボードを読む")
        case "contextMenus", "menus": String(localized: "右クリックのメニューに項目を足す")
        case "notifications": String(localized: "通知を出す")
        case "alarms": String(localized: "決まった時刻に動く")
        case "activeTab": String(localized: "押したときに、そのタブのページを読み書きする")
        case "nativeMessaging": String(localized: "ほかのアプリと連携する（Vamos では使えません）")
        default: permission
        }
    }

    /// すべてのサイトに当たるか。文字の比べではなく WebKit の解釈で決める（`*://*/` や `https://*/foo*` も当たる）
    static func isAllSites(_ pattern: String) -> Bool {
        if ["<all_urls>", "*://*/*", "http://*/*", "https://*/*"].contains(pattern) { return true }
        guard let match = try? WKWebExtension.MatchPattern(string: pattern) else { return false }
        return match.matchesAllURLs || match.matchesAllHosts
    }

    private static func hostName(_ pattern: String) -> String {
        guard let range = pattern.range(of: "://") else { return pattern }
        let rest = pattern[range.upperBound...]
        return String(rest.prefix { $0 != "/" })
    }

    // MARK: - Chrome の拡張機能（3.1）

    struct ChromeExtension: Identifiable {
        var id: String { chromeID + "|" + profile }
        let chromeID: String
        /// Chrome のプロファイルのフォルダ名
        let profile: String
        let folder: URL
        let webExtension: WKWebExtension
    }

    /// Chrome のプロファイルに入っている拡張機能（いちばん新しい版のフォルダ）。テーマとアプリは除く
    func chromeExtensions(in chrome: URL) async -> [ChromeExtension] {
        let fm = FileManager.default
        var found: [ChromeExtension] = []
        let profiles = ((try? fm.contentsOfDirectory(atPath: chrome.path(percentEncoded: false))) ?? [])
            .filter { $0 == "Default" || $0.hasPrefix("Profile ") }.sorted { $0 == "Default" || ($1 != "Default" && $0.localizedStandardCompare($1) == .orderedAscending) }
        for profile in profiles {
            let base = chrome.appending(path: profile).appending(path: "Extensions", directoryHint: .isDirectory)
            for chromeID in ((try? fm.contentsOfDirectory(atPath: base.path(percentEncoded: false))) ?? []).sorted() where chromeID.count == 32 {
                let versions = ((try? fm.contentsOfDirectory(atPath: base.appending(path: chromeID).path(percentEncoded: false))) ?? [])
                    .filter { !$0.hasPrefix(".") }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                guard let version = versions.last else { continue }
                let folder = base.appending(path: chromeID).appending(path: version, directoryHint: .isDirectory)
                guard let data = ChromeImport.read(folder.appending(path: "manifest.json"), limit: ExtensionStore.maxManifestBytes),
                      let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      manifest["theme"] == nil, manifest["app"] == nil,
                      let ext = try? await WKWebExtension(resourceBaseURL: folder) else { continue }
                found.append(ChromeExtension(chromeID: chromeID, profile: profile, folder: folder, webExtension: ext))
            }
        }
        return found
    }
}

// MARK: - 委譲先

extension ExtensionService: WKWebExtensionControllerDelegate {
    func webExtensionController(_ controller: WKWebExtensionController, openWindowsFor extensionContext: WKWebExtensionContext) -> [any WKWebExtensionWindow] {
        windows(for: extensionContext)
    }

    func webExtensionController(_ controller: WKWebExtensionController, focusedWindowFor extensionContext: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        guard let front = windows?.frontNormalController, !front.isPrivate else { return nil }
        return windows(for: extensionContext).first { $0.id == front.windowID }
    }

    /// 新しいタブ（8.3）：http・https はページが開いたタブと同じ扱いで開く。拡張機能のページは小さなウインドウに出す
    func webExtensionController(_ controller: WKWebExtensionController, openNewTabUsing configuration: WKWebExtension.TabConfiguration, for extensionContext: WKWebExtensionContext, completionHandler: @escaping ((any WKWebExtensionTab)?, (any Error)?) -> Void) {
        openTab(configuration.url, context: extensionContext, select: configuration.shouldBeActive, completionHandler)
    }

    func webExtensionController(_ controller: WKWebExtensionController, openNewWindowUsing configuration: WKWebExtension.WindowConfiguration, for extensionContext: WKWebExtensionContext, completionHandler: @escaping ((any WKWebExtensionWindow)?, (any Error)?) -> Void) {
        // ウインドウは増やさない。最初の URL を新しいタブで開く
        openTab(configuration.tabURLs.first, context: extensionContext, select: true) { [weak self] tab, error in
            completionHandler((tab as? ExtensionTab).flatMap { self?.window(containing: $0.id) }, error)
        }
    }

    private func openTab(_ url: URL?, context: WKWebExtensionContext, select: Bool, _ completion: @escaping ((any WKWebExtensionTab)?, (any Error)?) -> Void) {
        let failure = NSError(domain: WKWebExtensionContext.errorDomain, code: 1, userInfo: [NSLocalizedDescriptionKey: "Not supported in Vamos"])
        guard let url else { return completion(nil, failure) }
        if url.scheme?.lowercased() == "webkit-extension" {
            guard controllerContext(for: url, in: context) else { return completion(nil, failure) }
            showExtensionPage(url, context: context)
            return completion(nil, nil)
        }
        guard URLSchemePolicy.kind(of: url) == .web,
              let opener = windows(for: context).first.flatMap({ selectedTab(inWindow: $0.id) }) else { return completion(nil, failure) }
        let id = browser.openTab(url: url, origin: .page(opener: opener), select: select)
        completion(tab(id), nil)
    }

    /// 拡張機能のページの URL が、その拡張機能自身のものか
    private func controllerContext(for url: URL, in context: WKWebExtensionContext) -> Bool {
        context.webExtensionController?.extensionContext(for: url) === context
    }

    func webExtensionController(_ controller: WKWebExtensionController, openOptionsPageFor extensionContext: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        if let url = extensionContext.optionsPageURL { showExtensionPage(url, context: extensionContext) }
        completionHandler(nil)
    }

    func webExtensionController(_ controller: WKWebExtensionController, promptForPermissions permissions: Set<WKWebExtension.Permission>, in tab: (any WKWebExtensionTab)?, for extensionContext: WKWebExtensionContext, completionHandler: @escaping (Set<WKWebExtension.Permission>, Date?) -> Void) {
        guard mayPrompt(extensionContext) else { return completionHandler([], nil) }
        let names = permissions.map(\.rawValue)
        ask(extensionContext, lines: Self.describe(permissions: names, hosts: [])) { [weak self] allowed in
            if allowed { self?.remember(extensionContext, permissions: names) }
            completionHandler(allowed ? permissions : [], nil)
        }
    }

    func webExtensionController(_ controller: WKWebExtensionController, promptForPermissionMatchPatterns matchPatterns: Set<WKWebExtension.MatchPattern>, in tab: (any WKWebExtensionTab)?, for extensionContext: WKWebExtensionContext, completionHandler: @escaping (Set<WKWebExtension.MatchPattern>, Date?) -> Void) {
        guard mayPrompt(extensionContext) else { return completionHandler([], nil) }
        let hosts = matchPatterns.map(\.string)
        ask(extensionContext, lines: Self.describe(permissions: [], hosts: hosts)) { [weak self] allowed in
            if allowed { self?.remember(extensionContext, hosts: hosts) }
            completionHandler(allowed ? matchPatterns : [], nil)
        }
    }

    func webExtensionController(_ controller: WKWebExtensionController, promptForPermissionToAccess urls: Set<URL>, in tab: (any WKWebExtensionTab)?, for extensionContext: WKWebExtensionContext, completionHandler: @escaping (Set<URL>, Date?) -> Void) {
        guard mayPrompt(extensionContext) else { return completionHandler([], nil) }
        let hosts = urls.compactMap { $0.host() }
        ask(extensionContext, lines: [String(localized: "\(L10n.list(Array(Set(hosts)).sorted())) のページを読み、書き換える")]) { allowed in
            completionHandler(allowed ? urls : [], nil)
        }
    }

    func webExtensionController(_ controller: WKWebExtensionController, didUpdate action: WKWebExtension.Action, forExtensionContext context: WKWebExtensionContext) {
        iconCache[ObjectIdentifier(action)] = nil
        onChange?()
    }

    func webExtensionController(_ controller: WKWebExtensionController, presentActionPopup action: WKWebExtension.Action, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        guard let popover = action.popupPopover else { return completionHandler(nil) }
        present(popover, context: context)
        completionHandler(nil)
    }

    /// ネイティブアプリとの連携はいつも断る（6.6）
    func webExtensionController(_ controller: WKWebExtensionController, sendMessage message: Any, toApplicationWithIdentifier applicationIdentifier: String?, for extensionContext: WKWebExtensionContext, replyHandler: @escaping (Any?, (any Error)?) -> Void) {
        replyHandler(nil, NSError(domain: WKWebExtensionContext.errorDomain, code: 1, userInfo: [NSLocalizedDescriptionKey: "Native messaging is not available in Vamos"]))
    }

    func webExtensionController(_ controller: WKWebExtensionController, connectUsing port: WKWebExtension.MessagePort, for extensionContext: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        completionHandler(NSError(domain: WKWebExtensionContext.errorDomain, code: 1, userInfo: [NSLocalizedDescriptionKey: "Native messaging is not available in Vamos"]))
    }
}
