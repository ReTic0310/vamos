import SwiftUI

// MARK: - パスワード（9.7）

/// 選んだプロファイルの、保存したパスワードと「保存しない」サイト。表示とコピーは本人確認のあと
struct PasswordSettingsView: View {
    @Bindable var model: SettingsModel
    @State private var filter = ""
    /// 本人確認のあとに表示したパスワード（この画面を離れたら消す）
    @State private var revealed: [UUID: String] = [:]

    private var shown: [PasswordEntry] {
        let q = filter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return model.selectedPasswords }
        return model.selectedPasswords.filter { ($0.origin + " " + $0.username).lowercased().contains(q) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Lead(text: String(localized: "Vamos に保存したパスワードです。ログインの欄を選ぶと、そのサイトの候補が欄の下に出ます。パスワードはこの Mac のキーチェーンに置き、入力・表示・コピーの前に Touch ID かパスワードで確認します。Apple パスワードの項目は ⌘⇧P で入れられます。"))
            if !model.passwordsHardwareProtected {
                Label(String(localized: "この Mac には Secure Enclave がありません。パスワードとパスキーの鍵はキーチェーンに置き、使う前に Vamos が Touch ID かパスワードで確認します（チップが守る Mac より守りは弱くなります）。"),
                      systemImage: "exclamationmark.triangle")
                    .font(.system(size: 12))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
            HStack(spacing: 10) {
                if model.state.profiles.count > 1 {
                    Picker("プロファイル", selection: $model.selectedProfileID) {
                        ForEach(model.state.profiles) { Text($0.name).tag(Optional($0.id)) }
                    }
                    .fixedSize()
                }
                Spacer()
                if let progress = model.passwordImportProgress {
                    ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1)))
                        .frame(width: 80)
                    Text("読み込んでいます… \(progress.done) / \(progress.total)")
                        .font(.system(size: 12))
                        .foregroundStyle(SettingsStyle.fg2)
                        .monospacedDigit()
                }
                Button("CSV を読み込む…") { model.importPasswordsCSV() }
                    .help("Apple のパスワードアプリの「ファイル」→「パスワードを書き出す」で作った CSV を、このプロファイルへ読み込みます")
                    .disabled(model.passwordImportProgress != nil)
                Button("パスワードを書き出す (CSV)") { Task { await model.exportPasswordsCSV() } }
                    .help("このプロファイルのパスワードを、Chrome と同じ形式の CSV に書き出します。書き出す前に Touch ID かパスワードで確認します")
                    .disabled(model.selectedPasswords.isEmpty || model.passwordImportProgress != nil)
            }
            Text("パスキーとパスワードは、この Mac の Secure Enclave で守っているため、ほかの Mac には移りません。Mac を移るときは、先にパスワードを書き出してください（パスキーは新しい Mac でサイトごとに作り直します）。")
                .font(.system(size: 12))
                .foregroundStyle(SettingsStyle.fg2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4)
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(SettingsStyle.fg2)
                TextField("", text: $filter, prompt: Text("サイトやユーザー名で探す"))
                    .textFieldStyle(.plain)
            }
            .font(.system(size: 13))
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(SettingsStyle.panel, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(SettingsStyle.panelLine))
            BoxHead(text: String(localized: "保存したパスワード（\(model.selectedPasswords.count) 件）"))
            Panel {
                if shown.isEmpty {
                    SettingRow(title: model.selectedPasswords.isEmpty ? String(localized: "まだありません") : String(localized: "見つかりません"),
                               note: model.selectedPasswords.isEmpty ? String(localized: "サイトにログインすると、保存するかを尋ねます。パスワードアプリから書き出した CSV も読み込めます") : nil) { EmptyView() }
                }
                ForEach(shown) { entry in
                    PasswordRow(entry: entry, revealed: revealed[entry.id],
                                reveal: {
                                    if revealed[entry.id] != nil { revealed[entry.id] = nil; return }
                                    Task { if let password = await model.revealPassword(entry) { revealed[entry.id] = password } }
                                },
                                copy: { Task { await model.copyPassword(entry) } },
                                delete: { model.deletePassword(entry) })
                }
            }
            BoxHead(text: String(localized: "保存しないサイト"))
            Panel {
                if model.selectedNeverSave.isEmpty {
                    SettingRow(title: String(localized: "ありません"), note: String(localized: "保存の確認で「このサイトでは保存しない」を選んだサイトがここに並びます")) { EmptyView() }
                }
                ForEach(model.selectedNeverSave, id: \.self) { item in
                    SettingRow(title: item.origin, note: String(localized: "パスワードの保存を尋ねません")) {
                        MiniButton(symbol: "xmark.circle.fill", help: String(localized: "外す（次からまた尋ねます）")) { model.removeNeverSave(item) }
                    }
                }
            }
        }
        .onChange(of: model.selectedProfileID) { revealed = [:] }
        .onDisappear { revealed = [:] }
    }
}

/// パスワード 1 件：サイト、ユーザー名、（表示中なら）パスワード、表示・コピー・削除
private struct PasswordRow: View {
    let entry: PasswordEntry
    let revealed: String?
    let reveal: () -> Void
    let copy: () -> Void
    let delete: () -> Void

    var body: some View {
        SettingRow(title: entry.displayHost, note: note, tile: ("key.fill", Color(red: 0.98, green: 0.66, blue: 0.13))) {
            HStack(spacing: 2) {
                MiniButton(symbol: revealed == nil ? "eye" : "eye.slash", help: revealed == nil ? String(localized: "パスワードを表示") : String(localized: "パスワードを隠す"), action: reveal)
                MiniButton(symbol: "doc.on.doc", help: String(localized: "パスワードをコピー"), action: copy)
                MiniButton(symbol: "trash", help: String(localized: "このパスワードを削除"), action: delete)
            }
        }
        .textSelection(.enabled)
    }

    private var note: String {
        var lines = [entry.username.isEmpty ? String(localized: "（ユーザー名なし）") : entry.username]
        if entry.origin != "https://\(entry.host)", entry.origin != PasswordStore.unknownOrigin { lines.append(entry.origin) }
        if let revealed { lines.append(revealed) }
        return lines.joined(separator: "\n")
    }
}
