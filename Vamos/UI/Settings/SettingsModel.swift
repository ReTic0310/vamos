import AppKit
import Observation

/// 設定ウィンドウが読む状態の写しと、操作の受け口（10.4）。
/// 状態を変えるのは `Browser` だけなので、ここは写しを持って `Browser` に頼むだけにする
@MainActor
@Observable
final class SettingsModel {
    /// `Browser.Event.changed` のたびに差し替える
    var state: BrowserState
    /// 選んでいるプロファイル
    var selectedProfileID: UUID?
    /// 保存したパスキー（全プロファイル分。表示はプロファイルで絞る）
    var passkeys: [PasskeyRecord] = []

    @ObservationIgnored private let browser: Browser
    @ObservationIgnored private let runtime: TabRuntime
    @ObservationIgnored private let history: HistoryStore?
    @ObservationIgnored let dataDirectory: URL

    init(browser: Browser, runtime: TabRuntime, history: HistoryStore?, dataDirectory: URL) {
        self.browser = browser
        self.runtime = runtime
        self.history = history
        self.dataDirectory = dataDirectory
        self.state = browser.state
        self.selectedProfileID = browser.state.profiles.first?.id
        self.passkeys = runtime.passkeys.store.records
        runtime.passkeys.store.onChange = { [weak self] in
            guard let self else { return }
            self.passkeys = self.runtime.passkeys.store.records
        }
    }

    func refresh() {
        state = browser.state
        if selectedProfileID.map({ state.profile($0) == nil }) ?? true {
            selectedProfileID = state.profiles.first?.id
        }
    }

    // MARK: 一般

    var sidebarPinned: Bool {
        get { state.settings.sidebarPinned }
        set { browser.setSidebarPinned(newValue) }
    }

    var urlBar: URLBarMode {
        get { state.settings.urlBar }
        set { browser.setURLBarMode(newValue) }
    }

    /// 0 は「しない」
    var archiveAfterHours: Int {
        get { state.settings.archiveAfterHours ?? 0 }
        set { browser.updateSettings { $0.archiveAfterHours = newValue == 0 ? nil : newValue } }
    }

    /// Vamos が `https` の既定のアプリか（F-19）。設定を開くたびと、変えたあとに読み直す
    var isDefaultBrowser = false

    func refreshDefaultBrowser() { isDefaultBrowser = DefaultBrowser.isDefault }

    func makeDefaultBrowser() {
        DefaultBrowser.make { [weak self] isDefault in self?.isDefaultBrowser = isDefault }
    }

    /// メニューの「Arc から取り込む…」と同じ処理（AppDelegate）へ送る
    func importFromArc() {
        NSApp.sendAction(#selector(AppDelegate.importFromArc(_:)), to: nil, from: nil)
    }

    // MARK: プロファイル（全プロファイルで共通の設定）

    var searchEngine: SearchEngine {
        get { state.settings.searchEngine }
        set { browser.updateSettings { $0.searchEngine = newValue } }
    }

    var webInspector: Bool {
        get { state.settings.webInspector }
        set { browser.updateSettings { $0.webInspector = newValue } }
    }

    var suggestions: Bool {
        get { state.settings.suggestions }
        set { browser.updateSettings { $0.suggestions = newValue } }
    }

    /// プロファイルを使っている Space の名前
    func spaceNames(using profileID: UUID) -> [String] {
        state.spaces.filter { $0.profileID == profileID }.map(\.name)
    }

    func addProfile() {
        let names = Set(state.profiles.map(\.name))
        var name = "新しいプロファイル"
        var n = 2
        while names.contains(name) { name = "新しいプロファイル \(n)"; n += 1 }
        selectedProfileID = browser.createProfile(name: name)
    }

    func rename(_ id: UUID, to name: String) {
        browser.renameProfile(id, name: name.trimmingCharacters(in: .whitespaces))
    }

    func canDelete(_ id: UUID) -> Bool {
        browser.canDeleteProfile(id)
    }

    /// 確認してから消す。そのプロファイルのお気に入り・サイトのデータ・権限も消える
    func deleteSelected() {
        guard let id = selectedProfileID, canDelete(id), let profile = state.profile(id) else { return }
        let alert = NSAlert()
        alert.messageText = "プロファイル「\(profile.name)」を削除しますか？"
        alert.informativeText = "このプロファイルのお気に入り、ログイン情報などのサイトのデータ、サイトの権限も消えます。元には戻せません。"
        alert.addButton(withTitle: "削除")
        alert.addButton(withTitle: "キャンセル")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        browser.deleteProfile(id)
    }

    /// 選んだプロファイルの Cookie などを消す
    func clearSiteData() {
        guard let id = selectedProfileID, let profile = state.profile(id) else { return }
        let alert = NSAlert()
        alert.messageText = "「\(profile.name)」のサイトのデータをすべて消しますか？"
        alert.informativeText = "Cookie、サイトが保存したデータ、キャッシュを消します。このプロファイルで使っているサイトからはログアウトされます。"
        alert.addButton(withTitle: "消す")
        alert.addButton(withTitle: "キャンセル")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { await runtime.removeAllWebsiteData(profileID: id) }
    }

    /// 選んだプロファイルの履歴を消す
    func clearHistory() {
        guard let id = selectedProfileID, let profile = state.profile(id) else { return }
        let alert = NSAlert()
        alert.messageText = "「\(profile.name)」の履歴を消しますか？"
        alert.informativeText = "コマンドバーの候補に出る、このプロファイルで見たページの記録を消します。元には戻せません。"
        alert.addButton(withTitle: "消す")
        alert.addButton(withTitle: "キャンセル")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        history?.clear(profileID: id)
    }

    /// 選んだプロファイルのパスキー（新しい順）
    var selectedPasskeys: [PasskeyRecord] {
        guard let id = selectedProfileID else { return [] }
        return passkeys.filter { $0.profileID == id }.sorted { $0.createdAt > $1.createdAt }
    }

    /// サイトの権限をオリジンごとにまとめた 1 行
    struct PermissionSite: Identifiable {
        var origin: String
        var entries: [SitePermission]
        var id: String { origin }
        /// 「カメラ：許可・マイク：許可」
        var summary: String {
            entries.map { "\($0.kind.label)：\($0.decision == .allow ? "許可" : "許可しない")" }.joined(separator: "・")
        }
    }

    /// 選んだプロファイルのサイトの権限（オリジン順）
    var selectedPermissionSites: [PermissionSite] {
        guard let id = selectedProfileID else { return [] }
        let order: [SitePermission.Kind] = [.camera, .microphone, .geolocation, .notifications]
        return Dictionary(grouping: state.permissions.filter { $0.profileID == id }, by: \.origin)
            .map { PermissionSite(origin: $0.key, entries: $0.value.sorted { order.firstIndex(of: $0.kind)! < order.firstIndex(of: $1.kind)! }) }
            .sorted { $0.origin < $1.origin }
    }

    /// そのサイトの決定をすべて取り消す。次にサイトが求めたとき、また聞く
    func removePermissions(_ site: PermissionSite) {
        site.entries.forEach { browser.removePermission(id: $0.id) }
    }

    // MARK: 広告ブロック（9.10）

    func removeBlockerException(_ host: String) {
        browser.removeBlockerException(host)
    }

    /// 使っているリストと版。切ったサイトは、コマンドバーかメニューの「このサイトで広告ブロックを切る」で足す
    var blockerFooter: String {
        let lists = runtime.blocker.manifest?.lists.map { list in
            let name = list.name.hasPrefix("easyprivacy") ? "EasyPrivacy" : list.name.hasPrefix("easylist") ? "EasyList" : list.name
            return "\(name)（\(list.version.prefix(8))）"
        }.joined(separator: "・") ?? "—"
        return "広告とトラッカーを止めます。リスト：\(lists)。サイトが正しく動かないときは、そのページでコマンドバーから「このサイトで広告ブロックを切る」を選んでください。"
    }

    /// パスキーを 1 件消す。サイトの側には残るので、そのことを伝える
    func deletePasskey(_ record: PasskeyRecord) {
        let alert = NSAlert()
        let account = record.userName.isEmpty ? record.userDisplayName : record.userName
        alert.messageText = "\(record.rpID) のパスキーを削除しますか？"
        alert.informativeText = (account.isEmpty ? "" : "アカウント：\(account)\n") + "削除すると、このパスキーではログインできなくなります。サイトのアカウント設定に残る登録は、サイトの側で消してください。"
        alert.addButton(withTitle: "削除")
        alert.addButton(withTitle: "キャンセル")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        runtime.passkeys.store.delete(record.id)
    }

    // MARK: ショートカット

    struct Shortcut: Identifiable, Hashable {
        var id: String { menu + "/" + title }
        var menu: String
        var title: String
        var keys: String
    }

    /// 定義はメインメニューにだけある（6.5）ので、メニューから集める
    static func shortcuts(in menu: NSMenu? = NSApp.mainMenu) -> [Shortcut] {
        guard let menu else { return [] }
        var result: [Shortcut] = []
        func walk(_ menu: NSMenu, top: String) {
            for item in menu.items {
                if let sub = item.submenu {
                    walk(sub, top: top.isEmpty ? sub.title : top)
                } else if !item.keyEquivalent.isEmpty, !item.isHidden, !item.isAlternate {
                    result.append(Shortcut(menu: top, title: item.title, keys: keys(item)))
                }
            }
        }
        walk(menu, top: "")
        return result
    }

    private static func keys(_ item: NSMenuItem) -> String {
        let m = item.keyEquivalentModifierMask
        var text = ""
        if m.contains(.control) { text += "⌃" }
        if m.contains(.option) { text += "⌥" }
        if m.contains(.shift) { text += "⇧" }
        if m.contains(.command) { text += "⌘" }
        let key: String
        switch item.keyEquivalent.unicodeScalars.first.map({ Int($0.value) }) {
        case NSLeftArrowFunctionKey: key = "←"
        case NSRightArrowFunctionKey: key = "→"
        case NSUpArrowFunctionKey: key = "↑"
        case NSDownArrowFunctionKey: key = "↓"
        case 0x0D: key = "↩"
        case 0x1B: key = "⎋"
        case 0x09: key = "⇥"
        case 0x08, 0x7F: key = "⌫"
        default: key = item.keyEquivalent.uppercased()
        }
        return text + key
    }

    // MARK: 詳細

    func revealDataDirectory() {
        NSWorkspace.shared.activateFileViewerSelecting([dataDirectory])
    }
}

/// 既定のブラウザ（F-19）。設定とはじめの案内から使う
@MainActor
enum DefaultBrowser {
    /// Vamos が `https` の既定のアプリか
    static var isDefault: Bool {
        guard let probe = URL(string: "https://example.com"),
              let app = NSWorkspace.shared.urlForApplication(toOpen: probe) else { return false }
        return Bundle(url: app)?.bundleIdentifier == Bundle.main.bundleIdentifier
    }

    /// 既定のブラウザにする。macOS が確かめの画面を出す。だめなら、システム設定の場所を案内する
    static func make(then done: @escaping @MainActor (Bool) -> Void) {
        let app = Bundle.main.bundleURL
        NSWorkspace.shared.setDefaultApplication(at: app, toOpenURLsWithScheme: "http") { error in
            Task { @MainActor in
                if error == nil, let probe = URL(string: "https://example.com"),
                   NSWorkspace.shared.urlForApplication(toOpen: probe) != app {
                    try? await NSWorkspace.shared.setDefaultApplication(at: app, toOpenURLsWithScheme: "https")
                }
                let isDefault = Self.isDefault
                done(isDefault)
                if error != nil, !isDefault {
                    let alert = NSAlert()
                    alert.messageText = "既定のブラウザにできませんでした"
                    alert.informativeText = "システム設定の「デスクトップと Dock」にある「デフォルトの Web ブラウザ」で、Vamos を選んでください。"
                    alert.addButton(withTitle: "システム設定を開く")
                    alert.addButton(withTitle: "閉じる")
                    if alert.runModal() == .alertFirstButtonReturn,
                       let url = URL(string: "x-apple.systempreferences:com.apple.Desktop-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        }
    }
}
