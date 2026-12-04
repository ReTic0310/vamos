import SwiftUI

// 設定ウィンドウの中身（10.4）。SwiftUI はここにだけ使う（6.2）。
// Roa の設定画面（Arc の設定ウィンドウにならったもの）と同じ作り：上にアイコンと名前のタブ、下に角丸の箱（まとまり）を並べ、
// 箱の中は「左に項目名と小さな説明、右に操作」の行を細い線で区切る。変更はその場で保存する。
// Vamos で作らない機能（Little Arc・Peek・Boosts・振り分けのルール・メンバーカードなど）と、サイドバーの幅（縁のドラッグで変える）の項目は置かない

// MARK: - 色と部品

/// Roa の options.css と同じ値（ライトとダークで切り替える）
enum SettingsStyle {
    static func dynamic(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light })
    }

    static let background = dynamic(light: NSColor(srgbRed: 0.925, green: 0.922, blue: 0.914, alpha: 1),
                                     dark: NSColor(srgbRed: 0.173, green: 0.169, blue: 0.157, alpha: 1))
    static let panel = dynamic(light: NSColor(white: 1, alpha: 0.72), dark: NSColor(white: 1, alpha: 0.035))
    static let panelLine = dynamic(light: NSColor(white: 0, alpha: 0.09), dark: NSColor(white: 1, alpha: 0.09))
    static let rowLine = dynamic(light: NSColor(white: 0, alpha: 0.07), dark: NSColor(white: 1, alpha: 0.075))
    static let fg2 = dynamic(light: NSColor(srgbRed: 0.12, green: 0.118, blue: 0.11, alpha: 0.6), dark: NSColor(srgbRed: 0.925, green: 0.922, blue: 0.91, alpha: 0.6))
    static let tabOn = dynamic(light: NSColor(white: 0, alpha: 0.06), dark: NSColor(white: 1, alpha: 0.075))
    static let accent = dynamic(light: NSColor(srgbRed: 0.122, green: 0.435, blue: 0.922, alpha: 1), dark: NSColor(srgbRed: 0.239, green: 0.545, blue: 0.992, alpha: 1))
}

/// 灰色の角丸の箱。中の行の間に線を引く
struct Panel<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            Group(subviews: content) { rows in
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    row
                    if index < rows.count - 1 {
                        Rectangle().fill(SettingsStyle.rowLine).frame(height: 1)
                    }
                }
            }
        }
        .background(SettingsStyle.panel, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(SettingsStyle.panelLine))
    }
}

/// 1 行：左に名前（下に小さな説明）、右に操作。色付きの小さなアイコンを左に置くこともできる
struct SettingRow<Trailing: View>: View {
    var title: String
    var note: String?
    var tile: (symbol: String, color: Color)?
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 14) {
            HStack(spacing: 10) {
                if let tile {
                    Image(systemName: tile.symbol)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 22, height: 22)
                        .background(tile.color, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 13))
                    if let note {
                        Text(note)
                            .font(.system(size: 11.5))
                            .foregroundStyle(SettingsStyle.fg2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(minHeight: 42)
    }
}

/// 箱の上の見出しと、箱の前に置く説明
struct Lead: View {
    var text: String
    var body: some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(SettingsStyle.fg2)
            .lineSpacing(3)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 4)
    }
}

struct BoxHead: View {
    var text: String
    var body: some View {
        Text(text)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(SettingsStyle.fg2)
            .padding(.horizontal, 4)
            .padding(.bottom, -6)
    }
}

/// 小さなスイッチ（Roa と同じく右端に置く）
struct SmallToggle: View {
    @Binding var isOn: Bool
    var body: some View {
        Toggle("", isOn: $isOn).toggleStyle(.switch).controlSize(.small).labelsHidden()
    }
}

// MARK: - 全体

struct SettingsRootView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case general, profiles, passwords, shortcuts, advanced
        var id: Self { self }

        var title: String {
            switch self {
            case .general: String(localized: "一般")
            case .profiles: String(localized: "プロファイル")
            case .passwords: String(localized: "パスワード")
            case .shortcuts: String(localized: "ショートカット")
            case .advanced: String(localized: "詳細")
            }
        }

        var symbol: String {
            switch self {
            case .general: "gearshape"
            case .profiles: "person.crop.circle"
            case .passwords: "key"
            case .shortcuts: "command"
            case .advanced: "slider.horizontal.3"
            }
        }
    }

    @Bindable var model: SettingsModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                ForEach(Tab.allCases) { item in
                    TabButton(tab: item, isOn: model.tab == item) { model.tab = item }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 30)
            .padding(.bottom, 7)
            .frame(maxWidth: .infinity)
            Rectangle().fill(SettingsStyle.panelLine).frame(height: 1)
            ScrollView {
                Group {
                    switch model.tab {
                    case .general: GeneralSettingsView(model: model)
                    case .profiles: ProfileSettingsView(model: model)
                    case .passwords: PasswordSettingsView(model: model)
                    case .shortcuts: ShortcutSettingsView(shortcuts: SettingsModel.shortcuts())
                    case .advanced: AdvancedSettingsView(model: model)
                    }
                }
                .padding(EdgeInsets(top: 22, leading: 32, bottom: 32, trailing: 32))
            }
            .scrollIndicators(.automatic)
        }
        .frame(width: 680, height: 600)
        .background(SettingsStyle.background)
        .ignoresSafeArea()
    }
}

private struct TabButton: View {
    let tab: SettingsRootView.Tab
    let isOn: Bool
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: tab.symbol)
                    .font(.system(size: 17, weight: .regular))
                    .frame(width: 24, height: 22)
                Text(tab.title).font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(isOn ? SettingsStyle.accent : (hovered ? Color.primary : SettingsStyle.fg2))
            .frame(minWidth: 58)
            .padding(.horizontal, 8)
            .padding(.top, 5)
            .padding(.bottom, 4)
            .background(isOn ? SettingsStyle.tabOn : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                if isOn { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(SettingsStyle.panelLine, lineWidth: 0.5) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

// MARK: - 一般

struct GeneralSettingsView: View {
    @Bindable var model: SettingsModel
    /// 表示の言語（このアプリの AppleLanguages。次の起動から効く）
    @State private var language = L10n.choice()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Panel {
                SettingRow(title: String(localized: "既定のブラウザ"), note: String(localized: "ほかのアプリで開いたリンクを、新しいタブで開きます")) {
                    if model.isDefaultBrowser {
                        Label("使用中", systemImage: "checkmark.circle.fill")
                            .font(.system(size: 12.5))
                            .foregroundStyle(SettingsStyle.fg2)
                    } else {
                        Button("既定にする") { model.makeDefaultBrowser() }
                    }
                }
                if model.hasRouting {
                    SettingRow(title: String(localized: "リンクを合う Space で開く"), note: String(localized: "ほかのアプリで開いたリンクを、ふだんそのリンクを使う Space（ログインしているプロファイル）で開きます。はっきりしないときは今の Space で開きます。学んだ内容はこの Mac の中だけに置きます")) {
                        SmallToggle(isOn: $model.routingEnabled)
                    }
                    SettingRow(title: String(localized: "会議のリンクに予定を使う"), note: String(localized: "Google Meet・Zoom のリンクを、その会議の予定があるカレンダーのアカウントで開きます（カレンダーは読むだけ）")) {
                        SmallToggle(isOn: $model.routingCalendar)
                    }
                    SettingRow(title: String(localized: "学習した内容"), note: String(localized: "どのリンクをどの Space で使うかの記録を消します")) {
                        Button("消す…") { model.clearRouting() }
                    }
                }
            }
            Panel {
                SettingRow(title: String(localized: "サイドバー"), note: String(localized: "⌘S・サイドバーの左上のボタンでも切り替えられます。幅は右の縁をドラッグして変えます")) {
                    Picker("", selection: $model.sidebarPinned) {
                        Text("隠す（左端に寄せたら出す）").tag(false)
                        Text("固定（出しっぱなし）").tag(true)
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                SettingRow(title: String(localized: "上の URL バー"), note: String(localized: "常に出すと、バーの高さだけページを下げます。⌘⇧S でも切り替えられます")) {
                    Picker("", selection: $model.urlBar) {
                        Text("上端に寄せたら出す").tag(URLBarMode.hover)
                        Text("常に出す").tag(URLBarMode.toolbar)
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
            Panel {
                SettingRow(title: String(localized: "タブをアーカイブするまで"), note: String(localized: "最後に見てから時間の過ぎたタブを閉じ、ライブラリのアーカイブへ移します。ピン留めとお気に入りは対象外です")) {
                    Picker("", selection: $model.archiveAfterHours) {
                        Text("12 時間（既定）").tag(12)
                        Text("24 時間").tag(24)
                        Text("7 日").tag(24 * 7)
                        Text("30 日").tag(24 * 30)
                        Text("しない").tag(0)
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
            Panel {
                SettingRow(title: String(localized: "言語"), note: String(localized: "メニューや設定などの表示の言語です。次に Vamos を起動したときから変わります")) {
                    Picker("", selection: $language) {
                        Text("システムに合わせる").tag(L10n.Choice.system)
                        Text(verbatim: "日本語").tag(L10n.Choice.ja)
                        Text(verbatim: "English").tag(L10n.Choice.en)
                    }
                    .labelsHidden()
                    .fixedSize()
                    .onChange(of: language) { _, choice in
                        L10n.setChoice(choice)
                        model.languageRestartDeferred = false
                    }
                }
                if L10n.needsRelaunch(language), !model.languageRestartDeferred {
                    SettingRow(title: String(localized: "言語を切り替えるには再起動が必要です"),
                               note: String(localized: "開いているタブは元に戻りますが、プライベートウィンドウは閉じて元に戻りません。")) {
                        HStack(spacing: 8) {
                            Button(String(localized: "あとで")) { model.languageRestartDeferred = true }
                            Button(String(localized: "今すぐ再起動")) { model.relaunch?() }
                        }
                    }
                }
            }
            Panel {
                SettingRow(title: String(localized: "Arc から引っ越す"), note: String(localized: "Arc の Space・ピン留め・今日のタブ・お気に入り・プロファイル・履歴を、今の内容に足します")) {
                    Button("インポート…") { model.importFromArc() }
                }
                SettingRow(title: String(localized: "Chrome から引っ越す"), note: String(localized: "Chrome のプロファイルごとに Space を作り、テーマカラー・ブックマーク・サイトの拡大率・履歴を足します。パスワードとサイトの許可は移しません")) {
                    Button(String(localized: "settings.import.chrome", defaultValue: "インポート…")) { model.importFromChrome() }
                }
                SettingRow(title: String(localized: "はじめの案内"), note: String(localized: "初めて起動したときの案内を、もう一度見ます")) {
                    Button(String(localized: "settings.welcome.show", defaultValue: "表示")) { NSApp.sendAction(#selector(AppDelegate.showWelcome(_:)), to: nil, from: nil) }
                }
            }
        }
        .onAppear { model.refreshDefaultBrowser() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshDefaultBrowser()
        }
    }
}

// MARK: - プロファイル

struct ProfileSettingsView: View {
    @Bindable var model: SettingsModel
    @State private var renaming: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Lead(text: String(localized: "プロファイルを使うと、ログインやお気に入りなどのデータを Space ごとに分けられます。1 つのプロファイルを複数の Space で使えます。Space のプロファイルは、Space の右クリック →「プロファイルを設定」で変えられます。"))
            HStack(alignment: .top, spacing: 14) {
                profileBox
                    .frame(width: 210)
                VStack(alignment: .leading, spacing: 14) {
                    if let id = model.selectedProfileID, let profile = model.state.profile(id) {
                        selectedProfile(profile)
                    }
                    BoxHead(text: String(localized: "すべてのプロファイルに共通"))
                    Panel {
                        SettingRow(title: String(localized: "検索エンジン")) {
                            Picker("", selection: $model.searchEngine) {
                                ForEach(SearchEngine.allCases, id: \.self) { Text($0.name).tag($0) }
                            }
                            .labelsHidden()
                            .fixedSize()
                        }
                        SettingRow(title: String(localized: "検索候補を出す"), note: String(localized: "入力した文字を検索エンジンに送り、候補を受け取ります")) {
                            SmallToggle(isOn: $model.suggestions)
                        }
                    }
                }
            }
        }
    }

    /// 左の箱：プロファイルの一覧と、下に ＋ − 名前の変更
    private var profileBox: some View {
        VStack(spacing: 0) {
            Text("あなたのプロファイル")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(SettingsStyle.fg2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 6)
            VStack(spacing: 2) {
                ForEach(model.state.profiles) { profile in
                    ProfileRow(model: model, profile: profile, renaming: $renaming)
                }
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 8)
            Rectangle().fill(SettingsStyle.rowLine).frame(height: 1)
            HStack(spacing: 2) {
                MiniButton(symbol: "plus", help: String(localized: "新しいプロファイル")) {
                    model.addProfile()
                    renaming = model.selectedProfileID
                }
                MiniButton(symbol: "minus", help: String(localized: "選んだプロファイルを削除（使っている Space があると削除できません）")) { model.deleteSelected() }
                    .disabled(!(model.selectedProfileID.map(model.canDelete) ?? false))
                MiniButton(symbol: "pencil", help: String(localized: "名前を変更")) { renaming = model.selectedProfileID }
                Spacer()
            }
            .padding(4)
        }
        .background(SettingsStyle.panel, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(SettingsStyle.panelLine))
    }

    @ViewBuilder
    private func selectedProfile(_ profile: Profile) -> some View {
        BoxHead(text: String(localized: "「\(profile.name)」のデータ"))
        Panel {
            SettingRow(title: String(localized: "履歴"), note: String(localized: "コマンドバーとライブラリに出る、見たページの記録"), tile: ("clock.arrow.circlepath", .indigo)) {
                Button("消す…") { model.clearHistory() }
            }
            SettingRow(title: String(localized: "サイトのデータ"), note: String(localized: "Cookie・サイトが保存したデータ・キャッシュ。ログインも外れます"), tile: ("trash.fill", Color(red: 0.925, green: 0.294, blue: 0.27))) {
                Button("すべて消す…") { model.clearSiteData() }
            }
        }
        BoxHead(text: String(localized: "パスキー"))
        Panel {
            if model.selectedPasskeys.isEmpty {
                SettingRow(title: String(localized: "まだありません"), note: String(localized: "サイトで「パスキーを作成」を選ぶと、この Mac に鍵を作って保存します。ログインのたびに Touch ID で確認します")) { EmptyView() }
            }
            ForEach(model.selectedPasskeys) { record in
                PasskeyRow(record: record) { model.deletePasskey(record) }
            }
        }
        BoxHead(text: String(localized: "サイトの権限"))
        Panel {
            if model.selectedPermissionSites.isEmpty {
                SettingRow(title: String(localized: "まだありません"), note: String(localized: "サイトがカメラ・マイク・通知を求めたときの決定がここに並びます")) { EmptyView() }
            }
            ForEach(model.selectedPermissionSites) { site in
                SettingRow(title: site.origin, note: site.summary) {
                    MiniButton(symbol: "xmark.circle.fill", help: String(localized: "取り消す（次にまた聞きます）")) { model.removePermissions(site) }
                }
            }
        }
        BoxHead(text: String(localized: "サイトごとの拡大率"))
        Panel {
            if model.selectedZoomSites.isEmpty {
                SettingRow(title: String(localized: "まだありません"), note: String(localized: "ページで ⌘+ / ⌘- を押すと、そのサイトの拡大率を覚えます。⌘0 で 100% に戻します")) { EmptyView() }
            }
            ForEach(model.selectedZoomSites, id: \.host) { site in
                SettingRow(title: site.host, note: SiteZoom.percent(site.zoom)) {
                    MiniButton(symbol: "xmark.circle.fill", help: String(localized: "100% に戻す")) { model.removeZoom(site.host) }
                }
            }
        }
    }
}

/// 箱の下の小さな四角いボタン（＋ − など）
struct MiniButton: View {
    let symbol: String
    let help: String
    let action: () -> Void
    @State private var hovered = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .medium))
                .frame(width: 24, height: 22)
                .foregroundStyle(isEnabled ? Color.primary.opacity(0.75) : Color.primary.opacity(0.25))
                .background(hovered && isEnabled ? SettingsStyle.tabOn : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { hovered = $0 }
    }
}

/// パスキー 1 件：サイト、アカウント、作った日、削除
private struct PasskeyRow: View {
    let record: PasskeyRecord
    let delete: () -> Void

    var body: some View {
        SettingRow(title: record.rpID, note: detail, tile: ("key.fill", Color(red: 0.204, green: 0.78, blue: 0.349))) {
            MiniButton(symbol: "trash", help: String(localized: "このパスキーを削除"), action: delete)
        }
    }

    private var detail: String {
        let account = record.userName.isEmpty ? record.userDisplayName : record.userName
        let date = record.createdAt.formatted(date: .abbreviated, time: .omitted)
        return account.isEmpty ? String(localized: "\(date) に作成") : String(localized: "\(account)・\(date) に作成")
    }
}

/// 一覧の 1 行。押すと選ぶ。名前の変更中はその場で書き換える
private struct ProfileRow: View {
    @Bindable var model: SettingsModel
    let profile: Profile
    @Binding var renaming: UUID?
    @State private var name = ""
    @FocusState private var focused: Bool

    private var isSelected: Bool { model.selectedProfileID == profile.id }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "person.crop.circle.fill")
                .font(.system(size: 15))
                .foregroundStyle(isSelected ? .white : SettingsStyle.fg2)
            VStack(alignment: .leading, spacing: 0) {
                if renaming == profile.id {
                    TextField("名前", text: $name)
                        .textFieldStyle(.plain)
                        .focused($focused)
                        .onSubmit(commit)
                        .onAppear { name = profile.name; focused = true }
                } else {
                    Text(profile.name).lineLimit(1)
                }
                let spaces = model.spaceNames(using: profile.id)
                Text(spaces.isEmpty ? String(localized: "使っている Space なし") : L10n.list(spaces))
                    .font(.system(size: 11))
                    .foregroundStyle(isSelected ? Color.white.opacity(0.75) : SettingsStyle.fg2)
                    .lineLimit(1)
            }
            .foregroundStyle(isSelected ? .white : .primary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(isSelected ? SettingsStyle.accent : .clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { model.selectedProfileID = profile.id; renaming = profile.id }
        .onTapGesture { model.selectedProfileID = profile.id }
        .onChange(of: focused) { if !$1 { commit() } }
    }

    private func commit() {
        defer { if renaming == profile.id { renaming = nil } }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty, trimmed != profile.name { model.rename(profile.id, to: trimmed) }
    }
}

// MARK: - ショートカット

struct ShortcutSettingsView: View {
    let shortcuts: [SettingsModel.Shortcut]
    @State private var filter = ""

    private var shown: [SettingsModel.Shortcut] {
        let q = filter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return shortcuts }
        return shortcuts.filter { ($0.title + " " + $0.menu + " " + $0.keys).lowercased().contains(q) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(SettingsStyle.fg2)
                TextField("", text: $filter, prompt: Text("機能の名前やキーで探す（例：コマンドバー）"))
                    .textFieldStyle(.plain)
            }
            .font(.system(size: 13))
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(SettingsStyle.panel, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(SettingsStyle.panelLine))
            let groups = Dictionary(grouping: shown, by: \.menu)
            let order = shown.map(\.menu).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            ForEach(order, id: \.self) { menu in
                BoxHead(text: menu)
                Panel {
                    ForEach(groups[menu] ?? []) { s in
                        SettingRow(title: s.title) { KeyCaps(keys: s.keys) }
                    }
                }
            }
            if shown.isEmpty {
                Lead(text: String(localized: "見つかりません"))
            }
        }
    }
}

/// キーを 1 つずつ小さな角丸の札で出す
private struct KeyCaps: View {
    let keys: String

    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(keys.enumerated()), id: \.offset) { _, key in
                Text(String(key))
                    .font(.system(size: 11.5, weight: .medium, design: .rounded))
                    .frame(minWidth: 20, minHeight: 20)
                    .padding(.horizontal, key.isLetter || key.isNumber ? 3 : 0)
                    .background(SettingsStyle.tabOn, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(SettingsStyle.panelLine, lineWidth: 0.5))
            }
        }
        .foregroundStyle(SettingsStyle.fg2)
    }
}

// MARK: - 詳細

struct AdvancedSettingsView: View {
    let model: SettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Panel {
                SettingRow(title: String(localized: "Web インスペクタを使う"), note: String(localized: "右クリックの「要素の詳細を表示」と、表示メニューの「Web インスペクタを開く」（⌥⌘I）で開きます"),
                           tile: ("terminal.fill", Color(red: 0.557, green: 0.361, blue: 0.965))) {
                    SmallToggle(isOn: Binding(get: { model.webInspector }, set: { model.webInspector = $0 }))
                }
            }
            BoxHead(text: String(localized: "拡張機能"))
            Panel {
                SettingRow(title: String(localized: "拡張機能を管理"), note: String(localized: "プロファイルごとに入れ、オン・オフ・外すを選びます（⌘⇧E）。プライベートウインドウでは動きません"),
                           tile: ("puzzlepiece.extension.fill", Color(red: 0.965, green: 0.584, blue: 0.184))) {
                    Button(String(localized: "開く…")) { NSApp.sendAction(#selector(AppDelegate.showExtensions(_:)), to: nil, from: nil) }
                }
            }
            BoxHead(text: String(localized: "広告ブロック"))
            Panel {
                SettingRow(title: String(localized: "広告ブロックを使う"), note: String(localized: "切ると、どのサイトでも広告を止めません。拡張機能の広告ブロックだけを使うときに"),
                           tile: ("hand.raised.fill", Color(red: 0.184, green: 0.482, blue: 0.965))) {
                    SmallToggle(isOn: Binding(get: { model.contentBlocker }, set: { model.contentBlocker = $0 }))
                }
            }
            Panel {
                if model.state.blockerExceptions.isEmpty {
                    SettingRow(title: String(localized: "広告ブロックを切ったサイトはありません"), note: model.blockerFooter, tile: ("hand.raised.fill", Color(red: 0.184, green: 0.482, blue: 0.965))) { EmptyView() }
                }
                ForEach(model.state.blockerExceptions, id: \.self) { host in
                    SettingRow(title: host, note: String(localized: "このサイトでは広告ブロックを切っています")) {
                        MiniButton(symbol: "xmark.circle.fill", help: String(localized: "広告ブロックを入れ直す")) { model.removeBlockerException(host) }
                    }
                }
            }
            if !model.state.blockerExceptions.isEmpty {
                Lead(text: model.blockerFooter)
            }
            BoxHead(text: String(localized: "フィルタリスト"))
            Panel {
                SettingRow(title: String(localized: "最終更新：\(model.blockerStatus.updated)"),
                           note: model.blockerStatus.error ?? String(localized: "1 日に 1 回、裏で取り直します"),
                           tile: ("arrow.triangle.2.circlepath", Color(red: 0.204, green: 0.78, blue: 0.349))) {
                    if model.blockerStatus.updating {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("今すぐ更新") { model.updateBlockerNow() }
                    }
                }
                ForEach(model.blockerStatus.lists) { list in
                    SettingRow(title: list.name) {
                        Text(list.version).font(.system(size: 12)).foregroundStyle(SettingsStyle.fg2)
                    }
                }
            }
            Panel {
                SettingRow(title: String(localized: "データの保存場所"),
                           note: model.dataDirectory.path(percentEncoded: false).replacingOccurrences(of: NSHomeDirectory(), with: "~"),
                           tile: ("folder.fill", Color(red: 0.231, green: 0.6, blue: 0.886))) {
                    Button("Finder で表示") { model.revealDataDirectory() }
                }
            }
        }
    }
}
