import SwiftUI

// 設定ウィンドウの中身（10.4）。SwiftUI はここにだけ使う（6.2）。
// 各行は「左に項目名、右に操作」、説明は項目名の下に小さく置く。変更はその場で保存する

struct GeneralSettingsView: View {
    @Bindable var model: SettingsModel

    var body: some View {
        Form {
            Section {
                LabeledContent {
                    if model.isDefaultBrowser {
                        Label("使用中", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.secondary)
                    } else {
                        Button("既定にする") { model.makeDefaultBrowser() }
                    }
                } label: {
                    Text("既定のブラウザ")
                    Text("ほかのアプリで開いたリンクを、今の Space の新しいタブで開きます")
                }
            }
            Section {
                Picker(selection: $model.sidebarPinned) {
                    Text("固定").tag(true)
                    Text("隠す").tag(false)
                } label: {
                    Text("サイドバー")
                    Text("隠すと、ポインタを窓の左端に寄せたときに重ねて出します。⌘S でも切り替えられます")
                }
                .pickerStyle(.segmented)
                .fixedSize()
                Picker(selection: $model.urlBar) {
                    Text("隠す").tag(URLBarMode.hover)
                    Text("常に表示").tag(URLBarMode.toolbar)
                } label: {
                    Text("URL バー")
                    Text("隠すと、ポインタをページの上端に寄せたときだけ出します。⌘⇧S でも切り替えられます")
                }
                .pickerStyle(.segmented)
                .fixedSize()
            }
            Section {
                Picker(selection: $model.archiveAfterHours) {
                    Text("12 時間").tag(12)
                    Text("24 時間").tag(24)
                    Text("7 日").tag(24 * 7)
                    Text("30 日").tag(24 * 30)
                    Text("しない").tag(0)
                } label: {
                    Text("タブを自動でアーカイブ")
                    Text("最後に見てから時間の過ぎたタブを閉じます。ピン留めとお気に入りは対象外です。閉じたタブはコマンドバーで探せます")
                }
            }
            Section {
                LabeledContent {
                    Button("取り込む…") { model.importFromArc() }
                } label: {
                    Text("Arc から取り込む")
                    Text("Space・ピン留め・お気に入り・プロファイルを、いまの内容に追加します。Arc の StorableSidebar.json を選んでください")
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { model.refreshDefaultBrowser() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshDefaultBrowser()
        }
    }
}

struct ProfileSettingsView: View {
    @Bindable var model: SettingsModel

    var body: some View {
        Form {
            Section {
                ForEach(model.state.profiles) { profile in
                    ProfileRow(model: model, profile: profile)
                }
            } header: {
                Text("プロファイル")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 2) {
                        Button { model.addProfile() } label: { Image(systemName: "plus").frame(width: 16, height: 16) }
                            .help("新しいプロファイル")
                        Button { model.deleteSelected() } label: { Image(systemName: "minus").frame(width: 16, height: 16) }
                            .help("選んだプロファイルを削除")
                            .disabled(!(model.selectedProfileID.map(model.canDelete) ?? false))
                        Spacer()
                    }
                    .buttonStyle(.borderless)
                    Text("ログインやお気に入りは、プロファイルごとに分かれます。Space のプロファイルは、Space の編集で変えられます。使っている Space があるプロファイルは削除できません。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let id = model.selectedProfileID, let profile = model.state.profile(id) {
                Section("「\(profile.name)」のデータ") {
                    LabeledContent {
                        Button("消す…") { model.clearHistory() }
                    } label: {
                        Text("履歴")
                        Text("コマンドバーの候補に出る、見たページの記録")
                    }
                    LabeledContent {
                        Button("すべて消す…") { model.clearSiteData() }
                    } label: {
                        Text("サイトのデータ")
                        Text("Cookie、サイトが保存したデータ、キャッシュ")
                    }
                }

                Section {
                    if model.selectedPasskeys.isEmpty {
                        Text("まだありません")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(model.selectedPasskeys) { record in
                        PasskeyRow(record: record) { model.deletePasskey(record) }
                    }
                } header: {
                    Text("パスキー")
                } footer: {
                    Text("サイトで「パスキーを作成」を選ぶと、この Mac に鍵を作って保存します。ログインのたびに Touch ID かパスワードで確認します。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section {
                    if model.selectedPermissionSites.isEmpty {
                        Text("まだありません")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(model.selectedPermissionSites) { site in
                        LabeledContent {
                            Button { model.removePermissions(site) } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.borderless)
                                .foregroundStyle(.secondary)
                                .help("取り消す（次にまた聞きます）")
                        } label: {
                            Text(site.origin)
                            Text(site.summary)
                        }
                    }
                } header: {
                    Text("サイトの権限")
                } footer: {
                    Text("サイトがカメラ・マイク・通知を求めたときの決定です。取り消すと、次に求められたときにまた聞きます。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Picker("検索エンジン", selection: $model.searchEngine) {
                    ForEach(SearchEngine.allCases, id: \.self) { Text($0.name).tag($0) }
                }
                Toggle(isOn: $model.suggestions) {
                    Text("検索候補を出す")
                    Text("入力した文字を検索エンジンに送り、候補を受け取ります")
                }
            } header: {
                Text("すべてのプロファイルに共通")
            }
        }
        .formStyle(.grouped)
    }
}

/// パスキー 1 件：サイト、アカウント、作った日、削除
private struct PasskeyRow: View {
    let record: PasskeyRecord
    let delete: () -> Void

    var body: some View {
        LabeledContent {
            Button(action: delete) { Image(systemName: "trash") }
                .buttonStyle(.borderless)
                .help("このパスキーを削除")
        } label: {
            Text(record.rpID)
            Text(detail)
        }
    }

    private var detail: String {
        let account = record.userName.isEmpty ? record.userDisplayName : record.userName
        let date = record.createdAt.formatted(date: .abbreviated, time: .omitted)
        return account.isEmpty ? "\(date) に作成" : "\(account)・\(date) に作成"
    }
}

/// 名前はその場で書き換えられる。行を押すと選ぶ
private struct ProfileRow: View {
    @Bindable var model: SettingsModel
    let profile: Profile
    @State private var name = ""
    @FocusState private var focused: Bool

    private var isSelected: Bool { model.selectedProfileID == profile.id }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "person.crop.circle")
                .foregroundStyle(.secondary)
            TextField("名前", text: $name)
                .textFieldStyle(.plain)
                .labelsHidden()
                .fixedSize()
                .focused($focused)
                .onSubmit(commit)
            Spacer(minLength: 8)
            let spaces = model.spaceNames(using: profile.id)
            Text(spaces.isEmpty ? "使っている Space はありません" : spaces.joined(separator: "、"))
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(isSelected ? Color.accentColor.opacity(0.22) : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .padding(.horizontal, -8)
        .padding(.vertical, -4)
        .contentShape(Rectangle())
        .onTapGesture { model.selectedProfileID = profile.id }
        .onAppear { name = profile.name }
        .onChange(of: profile.name) { name = $1 }
        .onChange(of: focused) {
            if $1 { model.selectedProfileID = profile.id } else { commit() }
        }
    }

    private func commit() {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { name = profile.name; return }
        if name != profile.name { model.rename(profile.id, to: name) }
    }
}

struct ShortcutSettingsView: View {
    let shortcuts: [SettingsModel.Shortcut]
    @State private var filter = ""

    private var shown: [SettingsModel.Shortcut] {
        let q = filter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return shortcuts }
        return shortcuts.filter { ($0.title + " " + $0.menu + " " + $0.keys).lowercased().contains(q) }
    }

    var body: some View {
        Form {
            Section {
                ForEach(shown) { s in
                    LabeledContent(s.title) {
                        Text(s.keys).monospaced().foregroundStyle(.secondary)
                    }
                }
            } header: {
                TextField("絞り込み", text: $filter, prompt: Text("絞り込み"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
            }
        }
        .formStyle(.grouped)
    }
}

struct AdvancedSettingsView: View {
    let model: SettingsModel

    var body: some View {
        Form {
            Section {
                if model.state.blockerExceptions.isEmpty {
                    Text("広告ブロックを切ったサイトはありません")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.state.blockerExceptions, id: \.self) { host in
                    LabeledContent {
                        Button { model.removeBlockerException(host) } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                            .help("広告ブロックを入れ直す")
                    } label: {
                        Text(host)
                    }
                }
            } header: {
                Text("広告ブロック")
            } footer: {
                Text(model.blockerFooter)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle(isOn: Binding(get: { model.webInspector }, set: { model.webInspector = $0 })) {
                    Text("Web インスペクタを使う")
                    Text("右クリックの「要素の詳細を表示」と、表示メニューの「Web インスペクタを開く」（⌥⌘I）で開きます")
                }
            } header: {
                Text("開発")
            }

            Section {
                LabeledContent {
                    Button("Finder で表示") { model.revealDataDirectory() }
                } label: {
                    Text("データの保存場所")
                    Text(model.dataDirectory.path(percentEncoded: false).replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                }
            }
        }
        .formStyle(.grouped)
    }
}
