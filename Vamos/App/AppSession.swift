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
    /// 起動時に画面へ出す知らせ（控えから読んだなど）
    let notice: String?
    /// 状態が変わった（UI を描き直す）
    var onChanged: (() -> Void)?

    init(directory: URL, dataStores: TabRuntime.DataStoreAccess = .live, passwordService: String = PasswordStore.keychainService) {
        // 状態ファイルからウィンドウとサイドバーを描いてから、選択中のタブの WebView を作る（11.1）
        let store = StateStore(directory: directory)
        let loaded = store.load()
        let browser = Browser(state: loaded.state)
        let runtime = TabRuntime(browser: browser, directory: store.directory, dataStores: dataStores, passwordService: passwordService)
        let history = HistoryStore(file: store.directory.appending(path: "history.sqlite"))
        self.store = store
        self.browser = browser
        self.runtime = runtime
        self.history = history
        routing = ExternalLinkRouting(router: SpaceRouter(file: store.directory.appending(path: "routing.json")), browser: browser, runtime: runtime)
        let notices = [loaded.notice, runtime.passkeys.store.notice, runtime.passwords.store.notice].compactMap { $0 }
        notice = notices.isEmpty ? nil : notices.joined(separator: "\n")
        // 状態を失ってプロファイルが作り直されても、パスキーとパスワードの記録は先頭のプロファイルで見えるようにする（消さない）
        let profiles = loaded.state.profiles.map(\.id)
        runtime.passkeys.store.adoptOrphans(profiles: profiles)
        runtime.passwords.store.adoptOrphans(profiles: profiles)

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
        browser.persist = { [weak store] in store?.scheduleSave($0) }
        browser.onEvent = { [weak self] in self?.handle($0) }
        // 前回消せなかったデータストアを、起動直後にやり直す（9.2）
        browser.state.pendingStoreRemovals.forEach(runtime.removeDataStore)
    }

    func handle(_ event: Browser.Event) {
        switch event {
        case .changed:
            runtime.applyInspectable()
            routing.stateChanged()
            onChanged?()
        case .preload(let id): runtime.preload(id)
        case .load(let id, let url): runtime.load(url, in: id)
        case .discard(let ids, let remove): runtime.discard(ids, removeSavedState: remove)
        case .removeDataStore(let id): runtime.removeDataStore(id)
        case .profileRemoved(let id):
            history.clear(profileID: id)
            runtime.passkeys.store.deleteAll(profileID: id)
            runtime.passwords.store.deleteAll(profileID: id)
        case .blockerExceptionsChanged: runtime.refreshBlocker()
        case .zoomChanged(let profileID, let host): runtime.applyZoom(profileID: profileID, host: host)
        }
    }

    /// 終了時とスリープ前：タブの状態、履歴、state.json を同期で書き切る（13 章）
    func saveEverything() {
        runtime.saveAllInteractionStates()
        history.flush()
        routing.pause()
        routing.router.saveNow()
        store.saveNow(browser.state)
    }
}
