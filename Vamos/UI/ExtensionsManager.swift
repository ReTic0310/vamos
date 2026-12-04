import AppKit
import SwiftUI
import WebKit

/// 拡張機能の管理の画面（拡張機能の設計書 3.3・3.4・6.2・9.2。Chrome の chrome://extensions にあたる）
@MainActor
final class ExtensionsManagerModel: ObservableObject {
    struct Card: Identifiable, Equatable {
        let id: UUID
        let name: String
        let version: String
        let summary: String
        let icon: NSImage?
        let source: String
        let isFolder: Bool
        let folderPath: String?
        let enabled: Bool
        let error: String?
        let pinned: Bool
        let siteAccess: ExtensionRecord.SiteAccess
        let scope: ExtensionRecord.Scope
        let profileNames: [String]
        let hasOptions: Bool
        let abilities: [String]
        let allSites: Bool
        let installedAt: Date

        static func == (a: Card, b: Card) -> Bool {
            a.id == b.id && a.name == b.name && a.version == b.version && a.enabled == b.enabled && a.error == b.error && a.pinned == b.pinned
                && a.siteAccess == b.siteAccess && a.scope == b.scope && a.profileNames == b.profileNames && a.hasOptions == b.hasOptions
        }
    }

    /// 入れる前の確認（6.2）
    struct Pending: Identifiable {
        let id = UUID()
        let candidates: [ExtensionService.Candidate]
        var scope: ExtensionRecord.Scope = .selected
        var profiles: Set<UUID>
    }

    /// Chrome の一覧（3.1）
    struct ChromeChoice: Identifiable {
        let id: String
        let item: ExtensionService.ChromeExtension
        let installed: Bool
        var selected = false
    }

    struct ChromeSheet: Identifiable {
        let id = UUID()
        var choices: [ChromeChoice]
        var scope: ExtensionRecord.Scope = .selected
        var profiles: Set<UUID>
    }

    /// 使うプロファイルの選び直し（3.4）
    struct ProfilesSheet: Identifiable {
        let id: UUID
        let name: String
        var scope: ExtensionRecord.Scope
        var profiles: Set<UUID>
    }

    let service: ExtensionService
    let browser: Browser
    @Published var profileID: UUID
    @Published var query = ""
    @Published private(set) var cards: [Card] = []
    /// 確認を閉じたら（キャンセル・シートの外し方を問わず）、入れなかった写しを消す。「入れる」で使ったものは消さない
    @Published var pending: Pending? {
        didSet {
            guard let old = oldValue, old.id != pending?.id, !confirmed.contains(old.id) else { return }
            old.candidates.forEach(service.cancel)
        }
    }
    private var confirmed: Set<UUID> = []
    @Published var chrome: ChromeSheet?
    @Published var profilesSheet: ProfilesSheet?
    @Published var details: UUID?
    @Published var message: String?
    @Published var busy = false

    init(service: ExtensionService, browser: Browser, profileID: UUID) {
        self.service = service
        self.browser = browser
        self.profileID = profileID
        refresh()
    }

    var profiles: [Profile] { browser.state.profiles }

    /// Chrome が入っている（拡張機能の置き場がある）
    var hasChrome: Bool {
        guard let chrome = AppDelegate.chromeDirectory else { return false }
        return FileManager.default.fileExists(atPath: chrome.appending(path: "Default").path(percentEncoded: false))
    }

    var visibleCards: [Card] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? cards : cards.filter { $0.name.lowercased().contains(q) || $0.summary.lowercased().contains(q) }
    }

    func refresh() {
        if browser.state.profile(profileID) == nil { profileID = browser.state.profiles[0].id }
        let names = Dictionary(browser.state.profiles.map { ($0.id.uuidString, $0.name) }, uniquingKeysWith: { a, _ in a })
        let size = CGSize(width: 32, height: 32)
        let new = service.store.records.filter { $0.isInstalled(in: profileID) }.map { record -> Card in
            let ext = service.loaded[record.id]
            let settings = record.settings(for: profileID)
            return Card(
                id: record.id, name: ext?.displayName ?? record.name, version: ext?.displayVersion ?? record.version,
                summary: ext?.displayDescription ?? "", icon: ext?.icon(for: size),
                source: record.source.kind == .chrome ? String(localized: "Chrome から") : String(localized: "フォルダから"),
                isFolder: record.source.kind == .folder, folderPath: record.source.path,
                enabled: settings?.enabled ?? false, error: service.loadErrors[record.id], pinned: settings?.pinned ?? false,
                siteAccess: settings?.siteAccess ?? .requested, scope: record.scope,
                profileNames: record.profiles.keys.compactMap { names[$0] }.sorted(),
                hasOptions: service.context(record.id, profileID: profileID)?.optionsPageURL != nil,
                abilities: ExtensionService.describe(permissions: record.grantedPermissions, hosts: record.grantedHosts),
                allSites: record.grantedHosts.contains(where: ExtensionService.isAllSites), installedAt: record.installedAt
            )
        }
        if new != cards { cards = new }
    }

    // MARK: 操作

    func setEnabled(_ id: UUID, _ on: Bool) { service.setEnabled(id, on, profileID: profileID); refresh() }
    func setPinned(_ id: UUID, _ on: Bool) { service.setPinned(id, on, profileID: profileID); refresh() }
    func setSiteAccess(_ id: UUID, _ access: ExtensionRecord.SiteAccess) { service.setSiteAccess(id, access, profileID: profileID); refresh() }
    func openOptions(_ id: UUID) { service.openOptions(id, profileID: profileID) }

    func remove(_ id: UUID) {
        guard let card = cards.first(where: { $0.id == id }) else { return }
        let alert = NSAlert()
        let profile = browser.state.profile(profileID)?.name ?? ""
        alert.messageText = String(localized: "「\(profile)」から「\(card.name)」を外しますか？")
        alert.informativeText = String(localized: "このプロファイルでの設定と保存したデータも消えます。")
        alert.addButton(withTitle: String(localized: "外す"))
        alert.addButton(withTitle: String(localized: "キャンセル"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task {
            await service.remove(id, from: profileID)
            details = nil
            refresh()
        }
    }

    func editProfiles(_ id: UUID) {
        guard let record = service.store.record(id) else { return }
        profilesSheet = ProfilesSheet(id: id, name: record.name, scope: record.scope,
                                      profiles: Set(record.profiles.keys.compactMap(UUID.init(uuidString:))))
    }

    func applyProfiles(_ sheet: ProfilesSheet) {
        guard let record = service.store.record(sheet.id) else { return }
        let all = Set(browser.state.profiles.map(\.id))
        let after = sheet.scope == .all ? all : sheet.profiles.intersection(all)
        let removed = Set(record.profiles.keys.compactMap(UUID.init(uuidString:))).subtracting(after)
        if !removed.isEmpty {
            let alert = NSAlert()
            let names = browser.state.profiles.filter { removed.contains($0.id) }.map(\.name)
            alert.messageText = String(localized: "\(L10n.list(names)) から外しますか？")
            alert.informativeText = String(localized: "外したプロファイルでの設定と保存したデータが消えます。")
            alert.addButton(withTitle: String(localized: "外す"))
            alert.addButton(withTitle: String(localized: "キャンセル"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        profilesSheet = nil
        Task {
            await service.setProfiles(sheet.id, scope: sheet.scope, selected: Array(after))
            refresh()
        }
    }

    // MARK: 入れる

    func chooseFolder(replacing: UUID? = nil) {
        guard !busy else { return }
        let panel = NSOpenPanel()
        panel.message = replacing == nil
            ? String(localized: "拡張機能のフォルダ（manifest.json のあるフォルダ）を選んでください")
            : String(localized: "読み込み直す拡張機能のフォルダを選んでください")
        panel.prompt = String(localized: "選ぶ")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if let id = replacing, let path = service.store.record(id)?.source.path { panel.directoryURL = URL(fileURLWithPath: path) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await prepare(url, source: .init(kind: .folder, path: url.path(percentEncoded: false)), replacing: replacing) }
    }

    private func prepare(_ folder: URL, source: ExtensionRecord.Source, replacing: UUID?) async {
        busy = true
        defer { busy = false }
        do {
            let accessing = folder.startAccessingSecurityScopedResource()
            defer { if accessing { folder.stopAccessingSecurityScopedResource() } }
            let candidate = try await service.prepare(folder: folder, source: source, replacing: replacing)
            let profiles: Set<UUID> = replacing.flatMap { service.store.record($0) }.map { Set($0.profiles.keys.compactMap(UUID.init(uuidString:))) } ?? [profileID]
            pending = Pending(candidates: [candidate], scope: replacing.flatMap { service.store.record($0)?.scope } ?? .selected, profiles: profiles)
        } catch {
            message = error.localizedDescription
        }
    }

    func cancelPending() {
        pending = nil
    }

    func confirmPending() {
        guard let pending else { return }
        confirmed.insert(pending.id)
        self.pending = nil
        Task {
            busy = true
            defer { busy = false }
            var failures: [String] = []
            for candidate in pending.candidates {
                do {
                    _ = try await service.install(candidate, scope: pending.scope, profiles: Array(pending.profiles))
                } catch {
                    service.cancel(candidate)
                    failures.append("\(candidate.webExtension.displayName ?? ""): \(error.localizedDescription)")
                }
            }
            if !failures.isEmpty { message = failures.joined(separator: "\n") }
            refresh()
        }
    }

    func openChrome() {
        guard !busy, let chrome = AppDelegate.chromeDirectory else { return }
        Task {
            busy = true
            let items = await service.chromeExtensions(in: chrome)
            busy = false
            guard !items.isEmpty else {
                message = String(localized: "Chrome に入っている拡張機能が見つかりません。")
                return
            }
            let profileID = profileID
            self.chrome = ChromeSheet(choices: items.map { item in
                let installed = service.store.record(chromeID: item.chromeID)?.isInstalled(in: profileID) == true
                return ChromeChoice(id: item.id, item: item, installed: installed)
            }, profiles: [profileID])
        }
    }

    func importChrome(_ sheet: ChromeSheet) {
        chrome = nil
        let chosen = sheet.choices.filter { $0.selected && !$0.installed }
        guard !chosen.isEmpty else { return }
        Task {
            busy = true
            defer { busy = false }
            var failures: [String] = []
            for choice in chosen {
                let item = choice.item
                do {
                    let existing = service.store.record(chromeID: item.chromeID)
                    if let existing {
                        // 別のプロファイルに入れてある：ファイルは共有して、このプロファイルにも足す（3.4）
                        let current = Set(existing.profiles.keys.compactMap(UUID.init(uuidString:)))
                        await service.setProfiles(existing.id, scope: sheet.scope == .all ? .all : existing.scope,
                                                  selected: Array(current.union(sheet.profiles)))
                        continue
                    }
                    let candidate = try await service.prepare(folder: item.folder, source: .init(kind: .chrome, chromeID: item.chromeID, chromeProfile: item.profile))
                    do {
                        _ = try await service.install(candidate, scope: sheet.scope, profiles: Array(sheet.profiles))
                    } catch {
                        service.cancel(candidate)
                        throw error
                    }
                } catch {
                    failures.append("\(item.webExtension.displayName ?? item.chromeID): \(error.localizedDescription)")
                }
            }
            if !failures.isEmpty { message = failures.joined(separator: "\n") }
            refresh()
        }
    }
}

// MARK: - 画面

struct ExtensionsManagerView: View {
    @ObservedObject var model: ExtensionsManagerModel

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                if model.visibleCards.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "puzzlepiece.extension").font(.system(size: 32)).foregroundStyle(.secondary)
                        Text(model.cards.isEmpty ? String(localized: "このプロファイルには拡張機能がありません") : String(localized: "見つかりません"))
                            .foregroundStyle(.secondary)
                        if model.cards.isEmpty {
                            Text(String(localized: "「Chrome から取り込む…」か「フォルダから読み込む…」で入れます。プライベートウインドウでは拡張機能は動きません。"))
                                .font(.system(size: 11)).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 360)
                        }
                    }
                    .frame(maxWidth: .infinity).padding(.top, 80)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 12)], spacing: 12) {
                        ForEach(model.visibleCards) { card in ExtensionCardView(card: card, model: model) }
                    }
                    .padding(16)
                }
            }
        }
        .frame(minWidth: 680, minHeight: 460)
        .overlay { if model.busy { ProgressView().controlSize(.large) } }
        .sheet(item: $model.pending) { _ in InstallSheet(model: model) }
        .sheet(item: $model.chrome) { _ in ChromeImportSheet(model: model) }
        .sheet(item: $model.profilesSheet) { _ in ProfilesSheetView(model: model) }
        .sheet(item: Binding(get: { model.details.flatMap { id in model.cards.first { $0.id == id } } }, set: { if $0 == nil { model.details = nil } })) { card in
            ExtensionDetailsView(card: card, model: model)
        }
        .alert(String(localized: "拡張機能"), isPresented: Binding(get: { model.message != nil }, set: { if !$0 { model.message = nil } })) {
            Button("OK") { model.message = nil }
        } message: {
            Text(model.message ?? "")
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Picker(String(localized: "プロファイル"), selection: $model.profileID) {
                ForEach(model.profiles) { profile in Text(profile.name).tag(profile.id) }
            }
            .frame(maxWidth: 220)
            .onChange(of: model.profileID) { model.refresh() }
            Button(String(localized: "Chrome から取り込む…")) { model.openChrome() }
                .disabled(!model.hasChrome || model.busy)
            Button(String(localized: "フォルダから読み込む…")) { model.chooseFolder() }
                .disabled(model.busy)
            Spacer()
            TextField(String(localized: "絞り込み"), text: $model.query).textFieldStyle(.roundedBorder).frame(width: 180)
        }
        .padding(12)
    }
}

struct ExtensionCardView: View {
    let card: ExtensionsManagerModel.Card
    @ObservedObject var model: ExtensionsManagerModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Group {
                    if let icon = card.icon { Image(nsImage: icon).resizable() } else { Image(systemName: "puzzlepiece.extension.fill").resizable().foregroundStyle(.secondary) }
                }
                .frame(width: 32, height: 32)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(card.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        Text(card.version).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    Text(card.summary).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                    Text(card.scope == .all ? String(localized: "\(card.source)・すべてのプロファイル") : card.source)
                        .font(.system(size: 10)).foregroundStyle(.tertiary)
                }
                Spacer(minLength: 0)
            }
            if let error = card.error {
                Text(error).font(.system(size: 11)).foregroundStyle(.red).lineLimit(3)
            }
            HStack(spacing: 8) {
                Button(String(localized: "詳細")) { model.details = card.id }
                Button(String(localized: "外す")) { model.remove(card.id) }
                if card.isFolder {
                    Button { model.chooseFolder(replacing: card.id) } label: { Image(systemName: "arrow.clockwise") }
                        .help(String(localized: "読み込み直す"))
                }
                Spacer()
                Toggle("", isOn: Binding(get: { card.enabled }, set: { model.setEnabled(card.id, $0) }))
                    .toggleStyle(.switch).labelsHidden().disabled(card.error != nil)
            }
            .controlSize(.small)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(card.error != nil ? Color.red : Color.primary.opacity(0.1), lineWidth: card.error != nil ? 1.5 : 0.5))
    }
}

struct ExtensionDetailsView: View {
    let card: ExtensionsManagerModel.Card
    @ObservedObject var model: ExtensionsManagerModel
    @Environment(\.dismiss) private var dismiss

    private var profilesText: String {
        card.scope == .all ? String(localized: "すべてのプロファイル") : L10n.list(card.profileNames)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                if let icon = card.icon { Image(nsImage: icon).resizable().frame(width: 32, height: 32) }
                VStack(alignment: .leading) {
                    Text(card.name).font(.system(size: 15, weight: .semibold))
                    Text("\(card.version)・\(card.source)・\(card.installedAt.formatted(date: .abbreviated, time: .omitted))").font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            if !card.summary.isEmpty { Text(card.summary).font(.system(size: 12)) }
            GroupBox(String(localized: "できること")) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(card.abilities.enumerated()), id: \.offset) { index, line in
                        Text("・" + line).font(.system(size: 12, weight: index == 0 && card.allSites ? .bold : .regular))
                    }
                    if card.abilities.isEmpty { Text(String(localized: "特別な権限はありません")).font(.system(size: 12)).foregroundStyle(.secondary) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Picker(String(localized: "サイトへのアクセス"), selection: Binding(get: { card.siteAccess }, set: { model.setSiteAccess(card.id, $0) })) {
                Text(String(localized: "求めたサイトすべて")).tag(ExtensionRecord.SiteAccess.requested)
                Text(String(localized: "押したときだけ")).tag(ExtensionRecord.SiteAccess.onClick)
            }
            Toggle(String(localized: "URL バーに固定する"), isOn: Binding(get: { card.pinned }, set: { model.setPinned(card.id, $0) }))
            HStack {
                Text(String(localized: "使うプロファイル：\(profilesText)"))
                Spacer()
                Button(String(localized: "使うプロファイル…")) { model.editProfiles(card.id) }
            }
            .font(.system(size: 12))
            if let path = card.folderPath { Text(String(localized: "元のフォルダ：\(path)")).font(.system(size: 11)).foregroundStyle(.secondary).textSelection(.enabled) }
            Text(String(localized: "プライベートウインドウでは動きません。")).font(.system(size: 11)).foregroundStyle(.secondary)
            HStack {
                if card.hasOptions { Button(String(localized: "オプション…")) { model.openOptions(card.id) } }
                Button(String(localized: "外す…")) { model.remove(card.id) }
                Spacer()
                Button(String(localized: "閉じる")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

/// 使うプロファイル（3.1・3.4 の形）
struct ProfileScopePicker: View {
    @Binding var scope: ExtensionRecord.Scope
    @Binding var selected: Set<UUID>
    let profiles: [Profile]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(String(localized: "使うプロファイル")).font(.system(size: 12, weight: .semibold))
            Picker("", selection: $scope) {
                Text(String(localized: "すべてのプロファイル（あとで作るものにも入る）")).tag(ExtensionRecord.Scope.all)
                Text(String(localized: "選んだプロファイルだけ")).tag(ExtensionRecord.Scope.selected)
            }
            .pickerStyle(.radioGroup).labelsHidden()
            if scope == .selected {
                HStack(spacing: 12) {
                    ForEach(profiles) { profile in
                        Toggle(profile.name, isOn: Binding(get: { selected.contains(profile.id) }, set: { on in
                            if on { selected.insert(profile.id) } else { selected.remove(profile.id) }
                        }))
                    }
                }
                .padding(.leading, 18)
            }
        }
    }
}

struct InstallSheet: View {
    @ObservedObject var model: ExtensionsManagerModel

    var body: some View {
        if let pending = model.pending {
            let ext = pending.candidates[0].webExtension
            let permissions = ext.requestedPermissions.map(\.rawValue)
            let hosts = ext.requestedPermissionMatchPatterns.map(\.string)
            let lines = ExtensionService.describe(permissions: permissions, hosts: hosts)
            let allSites = hosts.contains(where: ExtensionService.isAllSites)
            VStack(alignment: .leading, spacing: 12) {
                Text(pending.candidates[0].replacing == nil
                     ? String(localized: "「\(ext.displayName ?? "")」を入れますか？")
                     : String(localized: "「\(ext.displayName ?? "")」を読み込み直しますか？"))
                    .font(.system(size: 14, weight: .semibold))
                Text(String(localized: "できること：")).font(.system(size: 12))
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                        Text("・" + line).font(.system(size: 12, weight: index == 0 && allSites ? .bold : .regular))
                    }
                    if lines.isEmpty { Text(String(localized: "特別な権限はありません")).font(.system(size: 12)).foregroundStyle(.secondary) }
                }
                if !ext.errors.isEmpty {
                    Text(String(localized: "警告：\(ext.errors.map(\.localizedDescription).joined(separator: " / "))")).font(.system(size: 11)).foregroundStyle(.orange)
                }
                if pending.candidates[0].replacing == nil {
                    ProfileScopePicker(scope: Binding(get: { model.pending?.scope ?? .selected }, set: { model.pending?.scope = $0 }),
                                       selected: Binding(get: { model.pending?.profiles ?? [] }, set: { model.pending?.profiles = $0 }),
                                       profiles: model.profiles)
                }
                Text(String(localized: "信頼できる拡張機能だけを入れてください。許したサイトのページでは、拡張機能は何でもできます。"))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button(String(localized: "キャンセル")) { model.cancelPending() }.keyboardShortcut(.cancelAction)
                    Button(pending.candidates[0].replacing == nil ? String(localized: "入れる") : String(localized: "読み込み直す")) { model.confirmPending() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(pending.scope == .selected && pending.profiles.isEmpty)
                }
            }
            .padding(20)
            .frame(width: 460)
        }
    }
}

struct ChromeImportSheet: View {
    @ObservedObject var model: ExtensionsManagerModel

    var body: some View {
        if let sheet = model.chrome {
            VStack(alignment: .leading, spacing: 12) {
                Text(String(localized: "Chrome から取り込む")).font(.system(size: 14, weight: .semibold))
                Text(String(localized: "入れるものにチェックを付けてください。それぞれ、下に書いたことができるようになります。"))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(sheet.choices.enumerated()), id: \.element.id) { index, choice in
                            let ext = choice.item.webExtension
                            let hosts = ext.requestedPermissionMatchPatterns.map(\.string)
                            let lines = ExtensionService.describe(permissions: ext.requestedPermissions.map(\.rawValue), hosts: hosts)
                            HStack(alignment: .top, spacing: 8) {
                                Toggle("", isOn: Binding(get: { model.chrome?.choices[index].selected ?? false }, set: { model.chrome?.choices[index].selected = $0 }))
                                    .labelsHidden().disabled(choice.installed)
                                if let icon = ext.icon(for: CGSize(width: 20, height: 20)) { Image(nsImage: icon).resizable().frame(width: 20, height: 20) }
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(ext.displayName ?? choice.item.chromeID).font(.system(size: 12, weight: .semibold))
                                        Text(ext.displayVersion ?? "").font(.system(size: 10)).foregroundStyle(.secondary)
                                        if choice.installed { Text(String(localized: "入れてあります")).font(.system(size: 10)).foregroundStyle(.secondary) }
                                    }
                                    Text(lines.joined(separator: "、")).font(.system(size: 11, weight: hosts.contains(where: ExtensionService.isAllSites) ? .bold : .regular))
                                        .foregroundStyle(hosts.contains(where: ExtensionService.isAllSites) ? Color.orange : .secondary)
                                    if ext.requestedPermissions.contains(where: { $0.rawValue == "nativeMessaging" }) {
                                        Text(String(localized: "ほかのアプリとの連携を使うため、Vamos では動かない部分があります")).font(.system(size: 10)).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
                .frame(height: 300)
                ProfileScopePicker(scope: Binding(get: { model.chrome?.scope ?? .selected }, set: { model.chrome?.scope = $0 }),
                                   selected: Binding(get: { model.chrome?.profiles ?? [] }, set: { model.chrome?.profiles = $0 }),
                                   profiles: model.profiles)
                HStack {
                    Spacer()
                    Button(String(localized: "キャンセル")) { model.chrome = nil }.keyboardShortcut(.cancelAction)
                    Button(String(localized: "入れる")) { model.importChrome(sheet) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!sheet.choices.contains { $0.selected && !$0.installed } || (sheet.scope == .selected && sheet.profiles.isEmpty))
                }
            }
            .padding(20)
            .frame(width: 520)
        }
    }
}

struct ProfilesSheetView: View {
    @ObservedObject var model: ExtensionsManagerModel

    var body: some View {
        if let sheet = model.profilesSheet {
            VStack(alignment: .leading, spacing: 12) {
                Text(String(localized: "「\(sheet.name)」を使うプロファイル")).font(.system(size: 14, weight: .semibold))
                ProfileScopePicker(scope: Binding(get: { model.profilesSheet?.scope ?? .selected }, set: { model.profilesSheet?.scope = $0 }),
                                   selected: Binding(get: { model.profilesSheet?.profiles ?? [] }, set: { model.profilesSheet?.profiles = $0 }),
                                   profiles: model.profiles)
                Text(String(localized: "新しく入れたプロファイルでは、拡張機能の設定は引き継がず、はじめから始まります。"))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button(String(localized: "キャンセル")) { model.profilesSheet = nil }.keyboardShortcut(.cancelAction)
                    Button(String(localized: "完了")) { model.applyProfiles(sheet) }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(20)
            .frame(width: 440)
        }
    }
}

/// 管理の画面のウインドウ。1 つだけ開く
@MainActor
final class ExtensionsManagerWindowController: NSWindowController, NSWindowDelegate {
    let model: ExtensionsManagerModel

    init(model: ExtensionsManagerModel) {
        self.model = model
        let host = NSHostingController(rootView: ExtensionsManagerView(model: model))
        let window = NSWindow(contentViewController: host)
        window.title = String(localized: "拡張機能")
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        window.setContentSize(NSSize(width: 760, height: 540))
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// ⌘W は「タブを閉じる」に割り当てているので、ここではウインドウを閉じる
    @objc func closeTab(_ sender: Any?) {
        window?.performClose(sender)
    }
}
