import AppKit
import Observation
import UniformTypeIdentifiers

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
    /// 保存したパスワードと「保存しない」サイト（全プロファイル分。9.7）
    var passwords: [PasswordEntry] = []
    /// パスワードの鍵を Secure Enclave が守っているか（ない Mac では設定で知らせる）
    var passwordsHardwareProtected = true
    var neverSave: [PasswordNeverSave] = []
    /// 開いているタブ
    var tab: SettingsRootView.Tab = .general

    @ObservationIgnored private let browser: Browser
    @ObservationIgnored private let runtime: TabRuntime
    @ObservationIgnored private let history: HistoryStore?
    @ObservationIgnored let dataDirectory: URL
    @ObservationIgnored private let router: SpaceRouter?
    /// 書き切ってから起動し直す（AppDelegate.relaunch）。言語を変えたときの「今すぐ再起動」
    @ObservationIgnored var relaunch: (() -> Void)?
    /// 言語を変えたあとの「あとで」を選んだ（もう一度変えるまで出さない）
    var languageRestartDeferred = false

    init(browser: Browser, runtime: TabRuntime, history: HistoryStore?, dataDirectory: URL, router: SpaceRouter? = nil) {
        self.router = router
        self.routingEnabled = router?.isEnabled ?? false
        self.routingCalendar = router?.calendarEnabled ?? false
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
        refreshBlockerStatus()
        let previousBlocker = runtime.blocker.updater?.onChange
        runtime.blocker.updater?.onChange = { [weak self] in
            previousBlocker?()
            self?.refreshBlockerStatus()
        }
        let passwordStore = runtime.passwords.store
        passwordsHardwareProtected = passwordStore.sealer.isHardwareProtected
        passwords = passwordStore.entries
        neverSave = passwordStore.neverSave
        let previous = passwordStore.onChange
        passwordStore.onChange = { [weak self, weak passwordStore] in
            previous?()
            guard let self, let passwordStore else { return }
            self.passwords = passwordStore.entries
            self.neverSave = passwordStore.neverSave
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

    /// メニューの「Chrome から取り込む…」と同じ処理（AppDelegate）へ送る
    func importFromChrome() {
        NSApp.sendAction(#selector(AppDelegate.importFromChrome(_:)), to: nil, from: nil)
    }

    // MARK: プロファイル（全プロファイルで共通の設定）

    var searchEngine: SearchEngine {
        get { state.settings.searchEngine }
        set { browser.updateSettings { $0.searchEngine = newValue } }
    }

    /// 広告ブロックを使う（9.10）
    var contentBlocker: Bool {
        get { state.settings.contentBlocker }
        set { browser.updateSettings { $0.contentBlocker = newValue } }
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
        var name = String(localized: "新しいプロファイル")
        var n = 2
        while names.contains(name) { name = String(localized: "新しいプロファイル \(n)"); n += 1 }
        selectedProfileID = browser.createProfile(name: name)
    }

    func rename(_ id: UUID, to name: String) {
        browser.renameProfile(id, name: name.trimmingCharacters(in: .whitespaces))
    }

    /// パスワードの読み込みのあいだは、どのプロファイルも消せない（読み込み先を消すと、残りの行の行き場がなくなる）
    func canDelete(_ id: UUID) -> Bool {
        browser.canDeleteProfile(id) && passwordImportProgress == nil && !runtime.passwords.store.isImporting
    }

    /// 確認してから消す。そのプロファイルのお気に入り・サイトのデータ・権限も消える
    func deleteSelected() {
        guard let id = selectedProfileID, canDelete(id), let profile = state.profile(id) else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "プロファイル「\(profile.name)」を削除しますか？")
        alert.informativeText = String(localized: "このプロファイルのお気に入り、ログイン情報などのサイトのデータ、サイトの権限も消えます。元には戻せません。")
        // 保存したパスワードとパスキー（キーチェーンと Secure Enclave の鍵も）が消えることを、数で伝える
        let passwordCount = runtime.passwords.store.ownedCount(profileID: id)
        let passkeyCount = runtime.passkeys.store.ownedCount(profileID: id)
        if passwordCount > 0 || passkeyCount > 0 {
            alert.informativeText += "\n" + String(localized: "このプロファイルに保存したパスワード \(passwordCount) 件とパスキー \(passkeyCount) 件も削除されます。")
        }
        alert.addButton(withTitle: String(localized: "削除"))
        alert.addButton(withTitle: String(localized: "キャンセル"))
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        browser.deleteProfile(id)
    }

    // MARK: 外部リンクの振り分け（9.15）

    var hasRouting: Bool { router != nil }

    var routingEnabled: Bool {
        didSet { router?.isEnabled = routingEnabled }
    }

    /// 会議のリンクを、カレンダーの予定（どのアカウントの予定か）で振り分ける。入れたときだけ OS が許可を聞く
    var routingCalendar: Bool = false {
        didSet {
            guard routingCalendar != oldValue else { return }
            router?.calendarEnabled = routingCalendar
            guard routingCalendar, !CalendarLookup.isAuthorized else { return }
            Task { @MainActor [weak self] in
                let granted = await (self?.requestCalendarAccess() ?? false)
                if !granted { self?.routingCalendar = false }
            }
        }
    }

    /// カレンダーの許可を求める（テストでは差し替える）
    @ObservationIgnored lazy var requestCalendarAccess: @MainActor () async -> Bool = { await CalendarLookup().requestAccess() }

    /// 学習した内容を消す
    func clearRouting() {
        let alert = NSAlert()
        alert.messageText = String(localized: "外部リンクの振り分けで学習した内容を消しますか？")
        alert.informativeText = String(localized: "どのリンクをどの Space で使うかの記録を消します。ピン留めや保存したパスワードからの判断は残ります。")
        alert.addButton(withTitle: String(localized: "消す"))
        alert.addButton(withTitle: String(localized: "キャンセル"))
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        router?.clear()
    }

    /// 選んだプロファイルの Cookie などを消す
    func clearSiteData() {
        guard let id = selectedProfileID, let profile = state.profile(id) else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "「\(profile.name)」のサイトのデータをすべて消しますか？")
        alert.informativeText = String(localized: "Cookie、サイトが保存したデータ、キャッシュを消します。このプロファイルで使っているサイトからはログアウトされます。")
        alert.addButton(withTitle: String(localized: "消す"))
        alert.addButton(withTitle: String(localized: "キャンセル"))
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { await runtime.removeAllWebsiteData(profileID: id) }
    }

    /// 選んだプロファイルの履歴を消す
    func clearHistory() {
        guard let id = selectedProfileID, let profile = state.profile(id) else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "「\(profile.name)」の履歴を消しますか？")
        alert.informativeText = String(localized: "このプロファイルで見たページの記録と、閉じたタブ（アーカイブ）、サイトごとの拡大率を消します。ほかで使っていないサイトのアイコン、Arc から取り込んだときの写し、状態の古い控えも消します。外部リンクの振り分けで学習した内容もリセットします。元には戻せません。")
        alert.addButton(withTitle: String(localized: "消す"))
        alert.addButton(withTitle: String(localized: "キャンセル"))
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        history?.clear(profileID: id, source: .user)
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
            L10n.list(entries.map { $0.decision == .allow ? String(localized: "\($0.kind.label)：許可") : String(localized: "\($0.kind.label)：許可しない") })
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

    // MARK: サイトごとの拡大率（9.0）

    /// 選んだプロファイルで覚えている拡大率（ホスト名の順）
    var selectedZoomSites: [(host: String, zoom: Double)] {
        guard let id = selectedProfileID, let zoom = state.profile(id)?.zoom else { return [] }
        return zoom.map { (host: $0.key, zoom: $0.value) }.sorted { $0.host < $1.host }
    }

    func removeZoom(_ host: String) {
        guard let id = selectedProfileID else { return }
        browser.removeZoom(profileID: id, host: host)
    }

    // MARK: 広告ブロック（9.10）

    func removeBlockerException(_ host: String) {
        browser.removeBlockerException(host)
    }

    /// 切ったサイトは、コマンドバーかメニューの「このサイトで広告ブロックを切る」で足す
    var blockerFooter: String {
        String(localized: "広告とトラッカーを止めます。サイトが正しく動かないときは、そのページでコマンドバーから「このサイトで広告ブロックを切る」を選んでください。")
    }

    // MARK: 広告ブロックのリスト（9.10）

    /// 使っているリストと版、最後に更新した時刻、更新中か。更新の知らせで差し替える
    struct BlockerStatus: Equatable {
        struct List: Equatable, Identifiable {
            var name: String
            var version: String
            var id: String { name }
        }
        var lists: [List] = []
        var updated: String = "—"
        var updating = false
        var error: String?
    }
    var blockerStatus = BlockerStatus()

    func refreshBlockerStatus() {
        let blocker = runtime.blocker
        var status = BlockerStatus()
        status.lists = blocker.manifest?.lists.map { .init(name: Self.listTitle($0.name), version: Self.listVersion($0.version)) } ?? []
        let updater = blocker.updater
        if let date = updater?.state.lastUpdate, blocker.manifest?.generation.hasPrefix("u") == true {
            status.updated = date.formatted(date: .abbreviated, time: .shortened)
        } else if let built = blocker.manifest?.built {
            status.updated = String(localized: "同梱の版（\(built.formatted(date: .abbreviated, time: .omitted))）")
        }
        status.updating = updater?.isUpdating ?? false
        status.error = updater?.state.lastError
        if status != blockerStatus { blockerStatus = status }
    }

    /// 「今すぐ更新」
    func updateBlockerNow() {
        Task {
            await runtime.blocker.updateLists(force: true)
            refreshBlockerStatus()
        }
    }

    static func listTitle(_ name: String) -> String {
        switch name {
        case "easylist": "EasyList"
        case "easyprivacy": "EasyPrivacy"
        case "adguard-japanese": String(localized: "AdGuard 日本語フィルタ")
        case "ublock-filters": "uBlock filters"
        case "ublock-privacy": "uBlock filters – Privacy"
        case "ublock-unbreak": "uBlock filters – Unbreak"
        case "ublock-quick-fixes": "uBlock filters – Quick fixes"
        default: name
        }
    }

    /// `202612030822` や `Wed, 02 Dec 2026 22:48:57 +0000` を短い日付に。それ以外（`2.0.78.94`）はそのまま
    static func listVersion(_ raw: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for format in ["yyyyMMddHHmm", "EEE, dd MMM yyyy HH:mm:ss Z"] {
            formatter.dateFormat = format
            formatter.timeZone = TimeZone(identifier: "UTC")
            if let date = formatter.date(from: raw) { return date.formatted(date: .numeric, time: .shortened) }
        }
        return raw
    }

    /// パスキーを 1 件消す。サイトの側には残るので、そのことを伝える
    func deletePasskey(_ record: PasskeyRecord) {
        let alert = NSAlert()
        let account = record.userName.isEmpty ? record.userDisplayName : record.userName
        alert.messageText = String(localized: "\(record.rpID) のパスキーを削除しますか？")
        alert.informativeText = (account.isEmpty ? "" : String(localized: "アカウント：\(account)\n")) + String(localized: "削除すると、このパスキーではログインできなくなります。サイトのアカウント設定に残る登録は、サイトの側で消してください。")
        alert.addButton(withTitle: String(localized: "削除"))
        alert.addButton(withTitle: String(localized: "キャンセル"))
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard runtime.passkeys.store.delete(record.id) else {
            let failure = NSAlert()
            failure.alertStyle = .warning
            failure.messageText = String(localized: "パスキーを削除できませんでした")
            failure.informativeText = String(localized: "記録を書けませんでした。ディスクの空きと権限を確かめてください。")
            presentAlert(failure)
            return
        }
    }

    // MARK: パスワード（9.7）

    /// 選んだプロファイルのパスワード（サイト順、同じサイトはユーザー名順）
    var selectedPasswords: [PasswordEntry] {
        guard let id = selectedProfileID else { return [] }
        return passwords.filter { $0.profileID == id }.sorted { ($0.host, $0.username) < ($1.host, $1.username) }
    }

    var selectedNeverSave: [PasswordNeverSave] {
        guard let id = selectedProfileID else { return [] }
        return neverSave.filter { $0.profileID == id }.sorted { $0.origin < $1.origin }
    }

    /// 本人確認を通したときだけ読む（5 分は聞き直さない）
    func revealPassword(_ entry: PasswordEntry) async -> String? {
        guard let context = await runtime.passwords.authenticate(String(localized: "\(entry.displayHost) のパスワードを表示"), nil) else { return nil }
        return runtime.passwords.store.password(of: entry.id, context: context)
    }

    /// 本人確認を通したら、クリップボードへ写す（クリップボードの履歴アプリには残さない印を付ける）
    func copyPassword(_ entry: PasswordEntry) async {
        guard let context = await runtime.passwords.authenticate(String(localized: "\(entry.displayHost) のパスワードをコピー"), nil),
              let password = runtime.passwords.store.password(of: entry.id, context: context) else { return }
        let pasteboard = NSPasteboard.general
        let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
        // この Mac に限る（ユニバーサルクリップボードで、同じ Apple アカウントのほかの端末へ渡さない。9.7）
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        pasteboard.setString(password, forType: .string)
        pasteboard.setString("", forType: concealed)
        // 30 秒たって、ほかのものを写していなければ消す（クリップボードに平文を残さない）
        let count = pasteboard.changeCount
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(30))
            if pasteboard.changeCount == count { pasteboard.clearContents() }
        }
    }

    func deletePassword(_ entry: PasswordEntry) {
        let alert = NSAlert()
        alert.messageText = String(localized: "\(entry.displayHost) のパスワードを削除しますか？")
        alert.informativeText = (entry.username.isEmpty ? "" : String(localized: "ユーザー名：\(entry.username)\n")) + String(localized: "キーチェーンからも消えます。元には戻せません。")
        alert.addButton(withTitle: String(localized: "削除"))
        alert.addButton(withTitle: String(localized: "キャンセル"))
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        runtime.passwords.store.delete(entry.id)
    }

    func removeNeverSave(_ item: PasswordNeverSave) {
        runtime.passwords.store.removeNeverSave(item)
    }

    /// CSV の読み込みの進み（済んだ数、全体）。読み込み中でなければ nil
    var passwordImportProgress: (done: Int, total: Int)?
    /// 知らせの表示（テストでは差し替えて、画面を出さない）
    @ObservationIgnored var presentAlert: @MainActor (NSAlert) -> Void = { _ = $0.runModal() }
    /// 書き出す先を選ばせる（テストでは差し替える）。既定の名前を受け取る
    @ObservationIgnored var chooseExportURL: @MainActor (String) -> URL? = { name in
        let panel = NSSavePanel()
        panel.message = String(localized: "書き出したファイルにはパスワードがそのまま書かれます。安全な場所に保存し、使い終わったら削除してください。")
        panel.prompt = String(localized: "書き出す")
        panel.nameFieldStringValue = name
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.canCreateDirectories = true
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// Apple のパスワードアプリの「ファイルに書き出す」で作った CSV を、選んだプロファイルへ読み込む
    func importPasswordsCSV() {
        guard passwordImportProgress == nil, let id = selectedProfileID, state.profile(id) != nil else { return }
        let panel = NSOpenPanel()
        panel.message = String(localized: "パスワードアプリや Arc・Chrome で書き出した CSV を選んでください")
        panel.prompt = String(localized: "読み込む")
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await importPasswordsCSV(from: url, into: id) }
    }

    /// 読み込みの本体。キーチェーンへ置くのは少しずつ進め、そのあいだも設定の画面を止めずに進みを出す
    func importPasswordsCSV(from url: URL, into id: UUID) async {
        guard passwordImportProgress == nil, let profile = state.profile(id) else { return }
        let alert = NSAlert()
        do {
            let text = try String(contentsOf: url, encoding: .utf8)
            let parsed = try PasswordCSV.parse(text)
            passwordImportProgress = (0, parsed.items.count)
            let result = await runtime.passwords.store.importCSV(parsed, into: id, chunk: 10, progress: { [weak self] done, total in
                self?.passwordImportProgress = (done, total)
            })
            passwordImportProgress = nil
            alert.messageText = String(localized: "「\(profile.name)」に \(result.added) 件を読み込みました")
            alert.informativeText = String(localized: "すでにあったもの・重なったもの \(result.duplicates) 件、URL かパスワードのない行 \(result.skipped) 件は飛ばしました。\n読み込んだ CSV にはパスワードがそのまま書かれています。不要になったら削除してください。")
        } catch {
            passwordImportProgress = nil
            alert.alertStyle = .warning
            alert.messageText = String(localized: "読み込めませんでした")
            switch error as? PasswordCSV.Failure {
            case .missingColumns:
                alert.informativeText = String(localized: "URL と Password の列が見つかりません。パスワードアプリの「ファイル」→「パスワードを書き出す」で作った CSV を選んでください。")
            case .unterminatedQuote:
                alert.informativeText = String(localized: "引用符（\"）が閉じられないままファイルが終わっています。ほかの行の値が混ざるおそれがあるため、1 件も読み込んでいません。ファイルを書き出し直してください。")
            default:
                alert.informativeText = String(localized: "ファイルを UTF-8 の CSV として読めません。")
            }
        }
        presentAlert(alert)
    }

    enum PasswordExport: Equatable {
        /// 書き出した数と、開けずに飛ばした数
        case exported(Int, failed: Int)
        case cancelled
        case failed
    }

    /// 選んだプロファイルのパスワードを、Chrome と同じ形式の CSV に書き出す（9.7）。
    /// 先に本人確認（毎回聞く）を通し、書き出す先を選ばせ、持ち主だけが読める権限（0600）で書く
    @discardableResult
    func exportPasswordsCSV() async -> PasswordExport {
        guard let id = selectedProfileID, let profile = state.profile(id), !runtime.passwords.store.entries(profileID: id).isEmpty else { return .cancelled }
        guard let context = await runtime.passwords.authenticate(String(localized: "パスワードを CSV に書き出す"), nil) else { return .cancelled }
        guard let url = chooseExportURL(String(localized: "Vamos パスワード") + " - \(profile.name).csv") else { return .cancelled }
        let (items, failed) = runtime.passwords.store.exportItems(profileID: id, context: context)
        let alert = NSAlert()
        let outcome: PasswordExport
        do {
            try PasswordCSV.write(PasswordCSV.export(items), to: url)
            outcome = .exported(items.count, failed: failed)
            alert.messageText = String(localized: "「\(profile.name)」の \(items.count) 件を書き出しました")
            alert.informativeText = String(localized: "ファイルにはパスワードがそのまま書かれています。移し終えたら削除してください。")
            if PasswordCSV.needsEscaping(items) {
                alert.informativeText += "\n" + String(localized: "= + - @ などで始まる値は、表計算ソフトで式として開かれないよう、先頭に ' を付けています。Vamos で読み込むと元に戻ります。ほかのアプリへ移すときは、その ' を消してください。")
            }
            if failed > 0 { alert.informativeText += "\n" + String(localized: "開けなかった \(failed) 件は書き出していません。") }
        } catch {
            outcome = .failed
            alert.alertStyle = .warning
            alert.messageText = String(localized: "書き出せませんでした")
            alert.informativeText = String(localized: "ファイルを書けませんでした。保存先を確かめてください。")
        }
        presentAlert(alert)
        return outcome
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
                    alert.messageText = String(localized: "既定のブラウザにできませんでした")
                    alert.informativeText = String(localized: "システム設定の「デスクトップと Dock」にある「デフォルトの Web ブラウザ」で、Vamos を選んでください。")
                    alert.addButton(withTitle: String(localized: "システム設定を開く"))
                    alert.addButton(withTitle: String(localized: "閉じる"))
                    if alert.runModal() == .alertFirstButtonReturn,
                       let url = URL(string: "x-apple.systempreferences:com.apple.Desktop-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        }
    }
}
