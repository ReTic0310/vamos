import Foundation

/// プライベートウィンドウ 1 枚ぶんの状態とタブ（9.17）。
/// - タブはふだんのサイドバーに入れず、state.json・履歴・アーカイブ・ファビコンのファイル・控えのどれにも書かない
/// - データストアはメモリだけのものをウィンドウごとに 1 つ作り、閉じたら捨てる（Cookie はふだんのプロファイルと分かれる）
/// - 起動し直しても戻さない
@MainActor
final class PrivateSession {
    let browser: Browser
    let runtime: TabRuntime
    let favicons: FaviconStore
    /// 状態が変わった（ウィンドウを描き直す）
    var onChanged: (() -> Void)?

    /// - Parameters:
    ///   - main: ふだんのタブ。広告ブロック・ダウンロード・パスワードの保管庫を共にする
    ///   - iconDirectory: ふだんのアイコンの置き場（読むだけ。書かない）
    ///   - passwordProfileID: 候補に出すパスワードのプロファイル（ふだんの先頭のプロファイル）
    init(main: TabRuntime, iconDirectory: URL, passwordProfileID: @escaping @MainActor () -> UUID?) {
        let browser = Browser(state: .privateSession())
        self.browser = browser
        runtime = TabRuntime(privateFor: main, browser: browser, passwordProfileID: passwordProfileID)
        favicons = FaviconStore(directory: iconDirectory, persistent: false)
        runtime.onPageFinish = { [weak favicons] in favicons?.pageDidFinish($0) }
        // 自動アンロード（9.4、9.17）：ふだんのタブと同じ決まりで外す（読み込み済みの上限とメモリ逼迫）。プライベートはタブの状態を
        // 書かないので、外したタブは選び直すと最後の URL を読み込み直し、戻る・進むの履歴はなくなる。外さないと、開くほど際限なく増える
        if main.isAutoUnloadEnabled { runtime.startAutoUnload() }
        // persist は付けない（保存しない）
        browser.onEvent = { [weak self] in self?.handle($0) }
    }

    var windowID: UUID { browser.focusedWindowID ?? browser.state.windows[0].id }

    func handle(_ event: Browser.Event) {
        switch event {
        case .changed:
            runtime.applyInspectable()
            onChanged?()
        case .preload(let id): runtime.preload(id)
        case .load(let id, let url): runtime.load(url, in: id)
        case .discard(let ids, let remove): runtime.discard(ids, removeSavedState: remove)
        case .blockerExceptionsChanged: runtime.refreshBlocker()
        case .zoomChanged(let profileID, let host): runtime.applyZoom(profileID: profileID, host: host)
        case .removeDataStore, .profileRemoved: break
        }
    }

    /// ウィンドウを閉じた：タブを捨て、データストアを手放す
    func close() {
        browser.onEvent = nil
        runtime.close()
        onChanged = nil
    }
}
