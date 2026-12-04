import Foundation

/// 状態・タブ・履歴を組み立てて、保存とプロファイルの後始末をつなぐ（13 章、9.2）。
/// ウィンドウを持たないので、NSApp なしで試せる。画面の描き直しは `onChanged` で外へ頼む
@MainActor
final class AppSession {
    let store: StateStore
    let browser: Browser
    let runtime: TabRuntime
    let history: HistoryStore
    /// 外部リンクの振り分け（9.15）
    let routing: ExternalLinkRouting
    /// 拡張機能（拡張機能の設計書）
    let extensions: ExtensionService
    /// 拡張機能の後始末のため、前に見たプロファイル（ID → データストアの ID）
    private var knownProfiles: [UUID: UUID]
    /// 起動時に画面へ出す知らせ（控えから読んだなど）
    let notice: String?
    /// 新しい版の Vamos が書いた状態だった（読まず、何も書かない。アプリは知らせて終わる）
    let newerVersion: Int?
    /// 状態が変わった（UI を描き直す）
    var onChanged: (() -> Void)?
    /// サイトのアイコン（アプリが作って渡す。履歴を消したときに、メモリの写しも捨ててもらう）
    weak var favicons: FaviconStore?

    init(directory: URL, dataStores: TabRuntime.DataStoreAccess = .live, passwordService: String = PasswordStore.keychainService) {
        // 状態ファイルからウィンドウとサイドバーを描いてから、選択中のタブの WebView を作る（11.1）
        let store = StateStore(directory: directory)
        let loaded = store.load()
        let browser = Browser(state: loaded.state)
        // 控えや空の状態から始めたときと、読めなかった状態のファイルを脇へ残してあるあいだは、
        // 今の状態にないタブの記録を消さない（利用者が残したファイルを戻せば、まだ使う）。脇のファイルを消せば、次の起動から消す
        let keepsOrphans = loaded.recovered || StateStore.hasSetAsideFiles(in: store.directory)
        let runtime = TabRuntime(browser: browser, directory: store.directory, dataStores: dataStores, passwordService: passwordService,
                                 removesOrphanedStates: !keepsOrphans)
        let history = HistoryStore(file: store.directory.appending(path: "history.sqlite"))
        self.store = store
        self.browser = browser
        self.runtime = runtime
        self.history = history
        routing = ExternalLinkRouting(router: SpaceRouter(file: store.directory.appending(path: "routing.json")), browser: browser, runtime: runtime)
        extensions = ExtensionService(store: ExtensionStore(stateDirectory: store.directory), browser: browser, keepsOrphans: keepsOrphans)
        knownProfiles = Dictionary(loaded.state.profiles.map { ($0.id, $0.dataStoreID) }, uniquingKeysWith: { a, _ in a })
        extensions.runtime = runtime
        extensions.dataStore = { [weak runtime] id in runtime?.dataStoreForExtensions(id) ?? .nonPersistent() }
        runtime.extensions = extensions
        let notices = [loaded.notice, runtime.passkeys.store.notice, runtime.passwords.store.notice].compactMap { $0 }
        notice = notices.isEmpty ? nil : notices.joined(separator: "\n")
        newerVersion = loaded.newerVersion
        // 持ち主のプロファイルがない記録は、先頭のプロファイルで見えるようにする。控え・空の状態から始めたときも
        // （失ったプロファイルのパスワードやパスキーを使えるように）。付け替えはメモリの上だけで、ファイルには書かない
        // （元の state.json を戻したとき、記録が元のプロファイルにあるように）。新しい版の状態のときは何もしない
        if loaded.newerVersion == nil {
            let profiles = loaded.state.profiles.map(\.id)
            runtime.passkeys.store.adoptOrphans(profiles: profiles)
            runtime.passwords.store.adoptOrphans(profiles: profiles)
        }

        // 履歴（F-13）：一番上の枠で確定したページと、その題名
        runtime.onCommit = { [weak browser, weak history, weak routing] id, url, weight in
            routing?.pageCommitted(id, url: url)
            guard let browser, let history, let profileID = browser.state.profileID(ofTab: id) else { return }
            history.record(profileID: profileID, url: url, title: nil, weight: weight)
        }
        runtime.onTitleChange = { [weak browser, weak history, weak routing] id, url, title in
            routing?.titleChanged(id, url: url, title: title)
            guard let browser, let history, let profileID = browser.state.profileID(ofTab: id) else { return }
            history.updateTitle(profileID: profileID, url: url, title: title)
        }
        // 利用者が履歴を消したら、外部リンクの振り分けで学んだ内容（見たサイトのハッシュ）も消す（9.15）。
        // プロファイルを消したときは、そのプロファイルの Space の分だけを捨てる（ほかのプロファイルの学習・塩・控えは残す）。
        // どちらも、見たページの跡（閉じたタブ・拡大率・アイコン・Arc の取り込みの写し・状態の控え）を消す（7.4）
        history.onClear = { [weak self, weak routing] profileID, source in
            switch source {
            case .user: routing?.forgetLearned()
            case .profileRemoved: routing?.forgetRemovedSpaces()
            }
            self?.forgetTraces(of: profileID)
        }
        // Arc の取り込みの写しは 30 日で消す（9.12）。新しい版の保存場所には手を付けない
        if loaded.newerVersion == nil { ImportCopies.removeExpired(in: store.directory) }
        browser.persist = { [weak store] in store?.scheduleSave($0, change: $1) }
        browser.onEvent = { [weak self] in self?.handle($0) }
        // 前回消せなかったデータストアを、起動直後にやり直す（9.2）
        browser.state.pendingStoreRemovals.forEach(runtime.removeDataStore)
    }

    /// 設定の「広告ブロックを使う」を当てる（9.10）。入れ直したらリストの自動更新も始め直す
    func applyContentBlockerSetting() {
        let on = browser.state.settings.contentBlocker
        guard runtime.blocker.isEnabled != on else { return }
        runtime.blocker.isEnabled = on
        if on, !StateStore.isUITest { runtime.blocker.startAutoUpdate(delay: 5) }
    }

    func handle(_ event: Browser.Event) {
        switch event {
        case .changed:
            runtime.applyInspectable()
            extensions.applyInspectable()
            applyContentBlockerSetting()
            // プロファイルが増えた：「すべてのプロファイル」の拡張機能を入れる（拡張機能の設計書 7.5）
            let profiles = Dictionary(browser.state.profiles.map { ($0.id, $0.dataStoreID) }, uniquingKeysWith: { a, _ in a })
            if Set(profiles.keys) != Set(knownProfiles.keys.filter { profiles[$0] != nil }) || profiles.count != knownProfiles.count {
                knownProfiles = profiles
                extensions.syncAll()
            }
            routing.stateChanged()
            onChanged?()
        case .preload(let id): runtime.preload(id)
        case .load(let id, let url): runtime.load(url, in: id)
        case .discard(let ids, let remove): runtime.discard(ids, removeSavedState: remove)
        case .removeDataStore(let id):
            // 拡張機能のコントローラが使っていると消せないので、先に手放す
            if let profileID = knownProfiles.first(where: { $0.value == id })?.key { extensions.detach(profileID) }
            runtime.removeDataStore(id)
        case .profileRemoved(let id):
            history.clear(profileID: id, source: .profileRemoved)
            runtime.passkeys.store.deleteAll(profileID: id)
            runtime.passwords.store.deleteAll(profileID: id)
            let dataStoreID = knownProfiles.removeValue(forKey: id)
            let installed = extensions.store.records.filter { $0.isInstalled(in: id) }.map(\.id)
            Task { [extensions] in await extensions.profileRemoved(id, dataStoreID: dataStoreID, installed: installed) }
        case .blockerExceptionsChanged: runtime.refreshBlocker()
        case .zoomChanged(let profileID, let host): runtime.applyZoom(profileID: profileID, host: host)
        }
    }

    /// 履歴を消したあと・プロファイルを消したあと（7.4）：そのプロファイルで見たページの跡を、ディスクに残さない。
    /// - 閉じたタブ（アーカイブ）とサイトごとの拡大率（`Browser.forgetBrowsing`）
    /// - アイコン：残るタブ・ピン留め・お気に入り・アーカイブ・ほかのプロファイルの履歴のどれも使わないホストのもの
    /// - Arc の取り込みの写し（`Imports/Arc-*.json`）と、読めずに脇へ残した履歴のファイル（`history.broken-*`）
    /// - 状態の控え：今の状態を書いてから、控えをすべてその写しに置き換える（`StateStore.replaceBackups`）
    /// 新しい版の状態を開いたとき（何も書かない）は何もしない
    func forgetTraces(of profileID: UUID) {
        guard newerVersion == nil else { return }
        browser.forgetBrowsing(profileID: profileID)
        var keep = browser.state.iconFileNames
        for profile in browser.state.profiles where profile.id != profileID {
            keep.formUnion(history.all(profileID: profile.id).compactMap { FaviconStore.fileName(for: $0.url) })
        }
        if !FaviconStore.removeIcons(in: store.directory, keeping: keep).isEmpty { favicons?.forgetRemoved() }
        ImportCopies.removeAll(in: store.directory)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: store.directory.path)) ?? []
        for name in names where name.hasPrefix("history.broken-") {
            try? FileManager.default.removeItem(at: store.directory.appending(path: name))
        }
        store.replaceBackups(with: browser.state)
    }

    /// 終了時とスリープ前：タブの状態、パスワードの使った日時、履歴、state.json を同期で書き切る（13 章）
    func saveEverything() {
        guard newerVersion == nil else { return }
        runtime.saveAllInteractionStates()
        // 自動入力の「使った日時」はまとめて書いているので、ここで書き切る
        runtime.passwords.store.flush()
        history.flush()
        routing.pause()
        routing.router.flush()
        store.saveNow(browser.state)
    }
}
