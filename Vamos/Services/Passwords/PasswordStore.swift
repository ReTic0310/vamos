import CryptoKit
import Foundation
import LocalAuthentication
import Security
import os

/// 保存したパスワード 1 件の、秘密でない情報（9.7）。パスワードそのものはキーチェーンにだけ置く
struct PasswordEntry: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var profileID: UUID
    /// `https://example.com`（スキーム・ホスト・ポート）
    var origin: String
    var username: String
    var createdAt: Date
    var lastUsedAt: Date?
    /// パスワードの鍵つきハッシュ（HMAC）。保存済みと同じかを、復号せずに比べる
    var fingerprint: String?

    /// 表示用のホスト名
    var host: String { PasswordOrigin(origin)?.host ?? origin }

    /// 画面に出す名前（持ち主の分からない項目は、画面の言語で「不明なサイト」と出す）
    var displayHost: String { origin == PasswordStore.unknownOrigin ? String(localized: "不明なサイト") : host }
}

/// 「このサイトでは保存しない」の 1 件（プロファイルごと）
struct PasswordNeverSave: Codable, Equatable, Hashable, Sendable {
    var profileID: UUID
    var origin: String
}

/// パスワードの保管庫（9.7）。秘密でない情報は `passwords.json`、パスワードはキーチェーンの汎用パスワード
/// （サービス名「Vamos Passwords」、アカウントは記録の ID、ロック中は読めずこの端末に限る）。プロファイルごとに分ける
@MainActor
final class PasswordStore {
    /// 開発版（Debug）は配布版のキーチェーンの項目に触れない（保存場所のフォルダも別。StateStore.folderName）
    #if DEBUG
    nonisolated static let keychainService = "Vamos Passwords Debug"
    #else
    nonisolated static let keychainService = "Vamos Passwords"
    #endif

    private let file: URL?
    /// キーチェーンのサービス名。テストでは毎回別の名前にして、利用者の項目に触れない
    let service: String
    /// ファイルに書く記録。持ち主のプロファイルは書き換えない（`adoptOrphans` は読むときだけ付け替える）
    private var storedEntries: [PasswordEntry] = []
    private var storedNeverSave: [PasswordNeverSave] = []
    /// 持ち主のプロファイルがない記録を見せるプロファイルと、起動したときになかった持ち主（`adoptOrphans`）。
    /// 起動のあとで作ったプロファイルの記録は付け替えない
    private var adoption: (profile: UUID, orphans: Set<UUID>)?
    /// 起動したときにあったプロファイル（`adoptOrphans` に渡したもの。`recoverFromKeychain` のあとで付け替え直す）
    private var adoptedProfiles: [UUID]?
    /// 見える記録（持ち主のない記録は、先頭のプロファイルのものとして見せる）
    var entries: [PasswordEntry] { storedEntries.map(adopted) }
    var neverSave: [PasswordNeverSave] { storedNeverSave.map(adopted) }
    private let logger = Logger(subsystem: "Vamos", category: "Passwords")
    /// 変わった（設定の一覧を描き直す）
    var onChange: (() -> Void)?
    /// この起動で消したプロファイル（`deleteAll`）。取り込みの途中で消されたら、残りの行を記録にもキーチェーンにも残さない
    private var deletedProfiles: Set<UUID> = []
    /// 取り込みの途中か（設定でプロファイルを消すボタンを止める）
    var isImporting: Bool { importDepth > 0 }

    private struct Contents: Codable {
        var entries: [PasswordEntry]
        var neverSave: [PasswordNeverSave]
    }

    /// パスワードの暗号化（Secure Enclave）。テスト用のサービス名では、本人確認の要らないソフトウェアの鍵にする
    let sealer: PasswordSealer

    /// 世代の控え（`backups/passwords-<日時>.json`）。書くたびに、書いた中身を置く
    private let snapshots: Snapshots?
    /// 読めなかったファイルを残せなかった。上書きしないよう、この起動では書かない
    private(set) var isReadOnly = false
    /// 起動時に画面へ出す知らせ（控えから読んだなど）
    private(set) var notice: String?
    /// キーチェーンにあるのに、記録も手がかりもない項目（`recoverFromKeychain` で数える）
    private(set) var orphanedAccounts: [UUID] = []

    /// - Parameter file: `nil` ならメモリの上だけ（テスト用。キーチェーンは使う）
    init(file: URL?, service: String = keychainService, sealer: PasswordSealer? = nil) {
        self.file = file
        self.service = service
        // ふだんの保存先：Secure Enclave があればそこの鍵。なければソフトウェアの鍵で、開くには本人確認を求める（9.7）
        let real = service == Self.keychainService
        self.sealer = sealer ?? PasswordSealer(service: service, mode: real && SecureEnclave.isAvailable ? .secureEnclave : .software, requiresContext: real)
        snapshots = file.map { Snapshots(directory: $0.deletingLastPathComponent().appending(path: "backups", directoryHint: .isDirectory), name: "passwords") }
        guard let file else { return }
        if DurableFile.exists(file) {
            if let contents = (try? Data(contentsOf: file)).flatMap({ try? JSONDecoder().decode(Contents.self, from: $0) }) {
                storedEntries = contents.entries
                storedNeverSave = contents.neverSave
                return
            }
            // 読めない記録を、次の保存で空の一覧に上書きしない（キーチェーンのパスワードが宙に浮く）。改名して残す。
            // 残せなければ、この起動では書かない
            if let broken = DurableFile.moveAside(file) {
                logger.error("passwords.json を読めず、\(broken.lastPathComponent, privacy: .public) として残した")
            } else {
                isReadOnly = true
                logger.error("passwords.json を読めず、残すこともできない。この起動では書かない")
            }
        }
        // 世代の控えのうち、読める一番新しいものから戻す
        for snapshot in snapshots?.list() ?? [] {
            guard let contents = (try? Data(contentsOf: snapshot)).flatMap({ try? JSONDecoder().decode(Contents.self, from: $0) }) else { continue }
            storedEntries = contents.entries
            storedNeverSave = contents.neverSave
            notice = String(localized: "パスワードの記録を読めなかったため、控えから戻しました。")
            logger.error("パスワードの記録を控え \(snapshot.lastPathComponent, privacy: .public) から戻した")
            if !isReadOnly { persist() }
            return
        }
    }

    func entries(profileID: UUID) -> [PasswordEntry] {
        entries.filter { $0.profileID == profileID }
    }

    /// 同じプロファイルで、オリジンが完全に同じもの
    func entries(profileID: UUID, origin: PasswordOrigin) -> [PasswordEntry] {
        let text = origin.description
        return entries.filter { $0.profileID == profileID && $0.origin == text }
    }

    func entry(_ id: UUID) -> PasswordEntry? {
        storedEntries.first { $0.id == id }.map(adopted)
    }

    /// そのプロファイルが持ち主の記録の数（プロファイルを消すと消える数。読むときだけ付け替えたものは数えない）
    func ownedCount(profileID: UUID) -> Int {
        storedEntries.count { $0.profileID == profileID }
    }

    /// ファイルに書いたままの記録（キーチェーンの手がかりには、付け替える前の持ち主を書く）
    private func storedEntry(_ id: UUID) -> PasswordEntry? {
        storedEntries.first { $0.id == id }
    }

    // MARK: 保存・更新・削除

    /// 新しく保存する。同じプロファイル・オリジン・ユーザー名のものがあれば、そのパスワードを替える
    @discardableResult
    func save(profileID: UUID, origin: PasswordOrigin, username: String, password: String, now: Date = Date()) -> PasswordEntry? {
        guard !password.isEmpty else { return nil }
        if let known = entries(profileID: profileID, origin: origin).first(where: { $0.username == username }) {
            return update(known.id, password: password) ? entry(known.id) : nil
        }
        let entry = PasswordEntry(id: UUID(), profileID: profileID, origin: origin.description, username: username, createdAt: now, lastUsedAt: nil,
                                  fingerprint: sealer.fingerprint(password))
        do {
            try storeSecret(password, entry: entry, isNew: true)
        } catch {
            logger.error("パスワードをキーチェーンに置けない：\(String(describing: error), privacy: .public)")
            return nil
        }
        storedEntries.append(entry)
        persist()
        return entry
    }

    @discardableResult
    func update(_ id: UUID, password: String) -> Bool {
        guard let entry = storedEntry(id), !password.isEmpty else { return false }
        do {
            try storeSecret(password, entry: entry)
        } catch {
            logger.error("パスワードを更新できない：\(String(describing: error), privacy: .public)")
            return false
        }
        if let index = storedEntries.firstIndex(where: { $0.id == id }) { storedEntries[index].fingerprint = sealer.fingerprint(password) }
        persist()
        return true
    }

    /// キーチェーンの暗号文を開く。`context` は本人確認を済ませたもの（設定の表示・入力のとき）。
    /// Secure Enclave の鍵は、確認を通した context がないと使えない（チップが守る）
    func password(of id: UUID, context: LAContext? = nil) -> String? {
        var query = keychainQuery(id)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let item = result as? Data else { return nil }
        // 手がかりと一緒に包んだもの（版 2）は、暗号文だけを取り出す
        let data = KeychainEnvelope.unwrap(item).secret
        if PasswordSealer.isSealed(data) {
            do {
                return try sealer.open(data, context: context)
            } catch {
                logger.error("パスワードを開けない：\(String(describing: error), privacy: .public)")
                return nil
            }
        }
        // 暗号化する前の形式：読めたら、その場で暗号文に置き換える
        guard let plain = String(data: data, encoding: .utf8) else { return nil }
        if let entry = storedEntry(id) { try? storeSecret(plain, entry: entry) }
        if let index = storedEntries.firstIndex(where: { $0.id == id }) {
            let fingerprint = sealer.fingerprint(plain)
            if storedEntries[index].fingerprint != fingerprint {
                storedEntries[index].fingerprint = fingerprint
                persist()
            }
        }
        return plain
    }

    /// 保存済みのパスワードと同じか（復号しない）。比べられなければ nil
    func isSame(_ id: UUID, password: String) -> Bool? {
        guard let stored = entry(id)?.fingerprint, let given = sealer.fingerprint(password) else { return nil }
        return stored == given
    }

    /// 使った日時を書くまでの間（自動入力のたびにメインで fsync しないよう、まとめて書く）
    var usedSaveDelay: Duration = .seconds(5)
    /// まだ書いていない「使った日時」がある
    private(set) var hasPendingUsedSave = false
    private var usedSaveTask: Task<Void, Never>?

    /// 使った日時を記録する。失ってもよい値なので、すぐには書かず `usedSaveDelay` のあとにまとめて書く（控えも取らない）。
    /// 終了・スリープでは `flush` が書き切る。保存・更新・削除は今までどおりその場で書く（そのときに、たまった日時も一緒に書く）
    func markUsed(_ id: UUID, at date: Date = Date()) {
        guard let index = storedEntries.firstIndex(where: { $0.id == id }) else { return }
        storedEntries[index].lastUsedAt = date
        onChange?()
        hasPendingUsedSave = true
        guard usedSaveTask == nil else { return }
        let delay = usedSaveDelay
        usedSaveTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    /// まとめている書き込みを今すぐ書く（終了・スリープの前）
    func flush() {
        usedSaveTask?.cancel()
        usedSaveTask = nil
        guard hasPendingUsedSave else { return }
        persist(snapshot: false)
    }

    /// 消す。キーチェーンの項目、記録、世代の控えの中のその記録も消す（控えから戻しても、消したものは戻らない）
    func delete(_ id: UUID) {
        guard entry(id) != nil else { return }
        SecItemDelete(keychainQuery(id) as CFDictionary)
        storedEntries.removeAll { $0.id == id }
        persist()
        scrubSnapshots { $0.id == id }
    }

    /// プロファイルを消したとき。パスワードと「保存しない」の一覧も消す。
    /// 持ち主のない記録（読むときだけ付け替えたもの）は消さない（元の状態を戻せば、まだ元のプロファイルで使う）
    func deleteAll(profileID: UUID) {
        // 取り込みの途中なら、残りの行はこのプロファイルに入れない（commitImport）
        deletedProfiles.insert(profileID)
        for entry in storedEntries where entry.profileID == profileID { SecItemDelete(keychainQuery(entry.id) as CFDictionary) }
        storedEntries.removeAll { $0.profileID == profileID }
        storedNeverSave.removeAll { $0.profileID == profileID }
        persist()
        scrubSnapshots(neverSaveOf: profileID) { $0.profileID == profileID }
    }

    /// 世代の控えから、消した記録（`removed` に当たるもの）と、消したプロファイルの「保存しない」を除いて書き直す。
    /// 今の中身の控えは `persist` が直前に置いたので、それは残る。読めない控えは、消した記録が残っているかもしれないので消す。
    /// この起動では書かない（読めなかった記録を残せなかった）ときは何もしない
    private func scrubSnapshots(neverSaveOf profileID: UUID? = nil, removed: (PasswordEntry) -> Bool) {
        guard let snapshots, !isReadOnly else { return }
        snapshots.rewriteAll { data in
            guard let data, var contents = try? JSONDecoder().decode(Contents.self, from: data) else { return .remove }
            let before = (contents.entries.count, contents.neverSave.count)
            contents.entries.removeAll(where: removed)
            if let profileID { contents.neverSave.removeAll { $0.profileID == profileID } }
            guard (contents.entries.count, contents.neverSave.count) != before else { return .keep }
            guard let rewritten = try? Self.encode(contents) else { return .remove }
            return .replace(rewritten)
        }
    }

    private static func encode(_ contents: Contents) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(contents)
    }

    // MARK: このサイトでは保存しない

    func isNeverSave(profileID: UUID, origin: PasswordOrigin) -> Bool {
        neverSave.contains(PasswordNeverSave(profileID: profileID, origin: origin.description))
    }

    func addNeverSave(profileID: UUID, origin: PasswordOrigin) {
        let item = PasswordNeverSave(profileID: profileID, origin: origin.description)
        guard !neverSave.contains(item) else { return }
        storedNeverSave.append(item)
        persist()
    }

    func removeNeverSave(_ item: PasswordNeverSave) {
        storedNeverSave.removeAll { adopted($0) == item }
        persist()
    }

    // MARK: CSV の取り込み

    struct ImportResult: Equatable, Sendable {
        var added = 0
        /// すでに同じサイト・ユーザー名があったもの、ファイルの中で重なったもの
        var duplicates = 0
        /// URL かパスワードがない、読めない行
        var skipped = 0
    }

    /// Apple のパスワードアプリが書き出した CSV を、選んだプロファイルへ入れる。同じサイト・ユーザー名のものは今あるほうを残す。
    /// 1 件ごとにキーチェーンへ暗号文と手がかりを置き、passwords.json と控えは最後に 1 回だけ書く
    /// （途中で落ちても、キーチェーンの手がかりから `recoverFromKeychain` で記録を戻せる）
    func importCSV(_ parsed: PasswordCSV.Parsed, into profileID: UUID, now: Date = Date()) -> ImportResult {
        var result = ImportResult(skipped: parsed.skipped)
        var seen = importKeys(profileID: profileID)
        beginImport()
        defer { endImport() }
        let pending = prepareImport(parsed.items[...], profileID: profileID, now: now, seen: &seen, result: &result)
        commitImport(pending, stored: Self.addKeychainItems(pending.map(\.row), service: service), profileID: profileID, result: &result)
        return result
    }

    /// `importCSV` と同じ。キーチェーンへ置くのは裏のスレッドで `chunk` 件ずつ行い、メインを止めない
    /// （キーチェーンへの追加は 1 件で数十〜百ミリ秒かかり、数百件では数十秒になる）。済むたびに `progress`（済んだ数、全体）を知らせる
    /// - Parameter mainSegment: メインで続けて動いた 1 区切りの時間（テストで、メインを止めないことを確かめる）
    func importCSV(_ parsed: PasswordCSV.Parsed, into profileID: UUID, now: Date = Date(), chunk: Int,
                   progress: (Int, Int) -> Void, mainSegment: ((Duration) -> Void)? = nil) async -> ImportResult {
        let clock = ContinuousClock()
        var segmentStart = clock.now
        var result = ImportResult(skipped: parsed.skipped)
        var seen = importKeys(profileID: profileID)
        let total = parsed.items.count
        let chunk = max(chunk, 1)
        let service = service
        beginImport()
        defer { endImport() }
        progress(0, total)
        for start in stride(from: 0, to: total, by: chunk) {
            let end = min(start + chunk, total)
            // 途中でプロファイルを消された：残りは入れない（読めなかった行として数える）
            if deletedProfiles.contains(profileID) {
                result.skipped += total - start
                break
            }
            let pending = prepareImport(parsed.items[start..<end], profileID: profileID, now: now, seen: &seen, result: &result)
            let rows = pending.map(\.row)
            mainSegment?(clock.now - segmentStart)
            let stored = await Task.detached(priority: .userInitiated) { Self.addKeychainItems(rows, service: service) }.value
            segmentStart = clock.now
            commitImport(pending, stored: stored, profileID: profileID, result: &result)
            progress(end, total)
        }
        mainSegment?(clock.now - segmentStart)
        return result
    }

    /// 取り込む 1 件。キーチェーンに置く前の記録と、置く中身（暗号文と手がかり）
    private struct PendingImport {
        var entry: PasswordEntry
        var row: KeychainRow
    }

    /// キーチェーンに足す 1 項目（裏のスレッドへ渡す）。`data` は手がかりと暗号文を包んだもの
    private struct KeychainRow: Sendable {
        var id: UUID
        var data: Data
    }

    private func importKeys(profileID: UUID) -> Set<String> {
        Set(entries(profileID: profileID).map { "\($0.origin)\n\($0.username)" })
    }

    /// 重なり・読めない行を除き、暗号文と手がかりを作る（メインで。軽い）
    private func prepareImport(_ items: ArraySlice<PasswordCSV.Item>, profileID: UUID, now: Date,
                               seen: inout Set<String>, result: inout ImportResult) -> [PendingImport] {
        var pending: [PendingImport] = []
        for item in items {
            guard let origin = item.origin else { result.skipped += 1; continue }
            let key = "\(origin.description)\n\(item.username)"
            guard !seen.contains(key) else { result.duplicates += 1; continue }
            seen.insert(key)
            let entry = PasswordEntry(id: UUID(), profileID: profileID, origin: origin.description, username: item.username, createdAt: now,
                                      lastUsedAt: nil, fingerprint: sealer.fingerprint(item.password))
            do {
                guard !item.password.isEmpty else { throw CocoaError(.coderInvalidValue) }
                pending.append(PendingImport(entry: entry, row: KeychainRow(id: entry.id, data: itemData(sealed: try sealer.seal(item.password), entry: entry))))
            } catch {
                result.skipped += 1
            }
        }
        return pending
    }

    /// キーチェーンに置けたものを記録に足す。待つあいだに同じサイト・ユーザー名を保存していたら、今あるほうを残す
    /// 待つあいだにプロファイルを消されていたら、キーチェーンに置いた分も消して何も足さない（次の起動で別のプロファイルに付け替えられないように）
    private func commitImport(_ pending: [PendingImport], stored: [Bool], profileID: UUID, result: inout ImportResult) {
        for (item, ok) in zip(pending, stored) {
            guard ok else { result.skipped += 1; continue }
            if deletedProfiles.contains(profileID) {
                SecItemDelete(keychainQuery(item.entry.id) as CFDictionary)
                result.skipped += 1
                continue
            }
            if entries.contains(where: { $0.profileID == profileID && $0.origin == item.entry.origin && $0.username == item.entry.username }) {
                SecItemDelete(keychainQuery(item.entry.id) as CFDictionary)
                result.duplicates += 1
                continue
            }
            storedEntries.append(item.entry)
            result.added += 1
            persist(deferredDuringImport: true)
        }
    }

    /// 新しい項目をキーチェーンに足す（どのスレッドからでも呼べる）。置けたか
    nonisolated private static func addKeychainItems(_ rows: [KeychainRow], service: String) -> [Bool] {
        rows.map { row in
            let status = SecItemAdd(newItemQuery(row.id, data: row.data, service: service) as CFDictionary, nil)
            if status != errSecSuccess {
                Logger(subsystem: "Vamos", category: "Passwords").error("取り込んだパスワードをキーチェーンに置けない：\(status, privacy: .public)")
            }
            return status == errSecSuccess
        }
    }

    /// 新しい項目。手がかりは中身（`data`）に包んであり、ほかのアプリが確認なしで読める属性には置かない
    nonisolated private static func newItemQuery(_ id: UUID, data: Data, service: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecAttrLabel as String: service,
            kSecAttrDescription as String: KeychainEnvelope.marker,
        ]
    }

    /// 中身を包み直す更新（暗号文と手がかりを中身へ、属性の手がかりは空に、版の印を付ける）。1 回の SecItemUpdate で替わる
    nonisolated private static func envelopeUpdate(_ data: Data) -> [String: Any] {
        [kSecValueData as String: data, kSecAttrGeneric as String: Data(), kSecAttrDescription as String: KeychainEnvelope.marker]
    }

    // MARK: 書き出し

    /// 選んだプロファイルのパスワードを、CSV に書く行として返す（サイト順）。`context` は本人確認を済ませたもの。
    /// 開けなかった項目の数も返す
    func exportItems(profileID: UUID, context: LAContext?) -> (items: [PasswordCSV.Item], failed: Int) {
        var items: [PasswordCSV.Item] = []
        var failed = 0
        for entry in entries(profileID: profileID).sorted(by: { ($0.host, $0.username) < ($1.host, $1.username) }) {
            guard entry.origin != Self.unknownOrigin, let password = password(of: entry.id, context: context) else { failed += 1; continue }
            items.append(PasswordCSV.Item(title: entry.host, url: entry.origin, username: entry.username, password: password))
        }
        return (items, failed)
    }

    // MARK: 保存とキーチェーン

    /// 取り込みのあいだは、取り込んだ行の書き込みだけをまとめ、passwords.json と控えを最後に 1 回だけ書く。
    /// ほかの変更（削除・保存など）はその場で書く（書く中身には、そこまでに取り込んだ行も入る）
    private var importDepth = 0
    private var persistPending = false

    private func beginImport() {
        importDepth += 1
    }

    private func endImport() {
        importDepth -= 1
        guard importDepth == 0, persistPending else { return }
        persistPending = false
        persist()
    }

    /// - Parameters:
    ///   - deferredDuringImport: 取り込んだ行を足した。取り込みのあいだは書かず、終わりにまとめて書く
    ///   - snapshot: 世代の控えも取る。中身が変わった（保存・更新・削除）ときだけ。使った日時だけのときは取らない
    private func persist(deferredDuringImport: Bool = false, snapshot: Bool = true) {
        if deferredDuringImport, importDepth > 0 {
            persistPending = true
            return
        }
        // 取り込みでたまった分も、まとめている使った日時も、ここで一緒に書く
        persistPending = false
        hasPendingUsedSave = false
        usedSaveTask?.cancel()
        usedSaveTask = nil
        if snapshot { onChange?() }
        guard let file, !isReadOnly else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try Self.encode(Contents(entries: storedEntries, neverSave: storedNeverSave))
            try DurableFile.write(data, to: file)
            if snapshot { snapshots?.take(data, at: Date()) }
        } catch {
            logger.error("パスワードの記録を保存できない：\(String(describing: error), privacy: .public)")
        }
    }

    private func keychainQuery(_ id: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString,
        ]
    }

    /// キーチェーンの項目に添える手がかり（サイト・ユーザー名・持ち主）。passwords.json を失っても、ここから記録を作り直せる。
    /// 項目の中身（`kSecValueData`）に暗号文と一緒に包む（`KeychainEnvelope`）。属性（`kSecAttrGeneric`）はほかのアプリが確認なしで
    /// 読めるので置かない。Secure Enclave の鍵では閉じない（記録を戻すときに Touch ID を求めない）
    struct KeychainHint: Codable, Equatable {
        var profileID: UUID
        var origin: String
        var username: String
        var createdAt: Date
    }

    private func hint(_ entry: PasswordEntry) -> Data {
        (try? JSONEncoder().encode(KeychainHint(profileID: entry.profileID, origin: entry.origin, username: entry.username, createdAt: entry.createdAt))) ?? Data()
    }

    /// キーチェーンに置く中身：手がかりと暗号文を包んだもの
    private func itemData(sealed: Data, entry: PasswordEntry) -> Data {
        KeychainEnvelope.wrap(hint: hint(entry), secret: sealed)
    }

    /// - Parameter isNew: 作ったばかりの ID（キーチェーンにまだないので、更新を試さずに足す）
    private func storeSecret(_ password: String, entry: PasswordEntry, isNew: Bool = false) throws {
        let data = itemData(sealed: try sealer.seal(password), entry: entry)
        var status = errSecItemNotFound
        if !isNew {
            status = SecItemUpdate(keychainQuery(entry.id) as CFDictionary, Self.envelopeUpdate(data) as CFDictionary)
        }
        if status == errSecItemNotFound {
            status = SecItemAdd(Self.newItemQuery(entry.id, data: data, service: service) as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    // MARK: 記録を失ったときの立て直し

    /// キーチェーンにある項目の属性（アカウント、前の版が属性に置いた手がかり、包んだ版の印）。中身は読まない
    private struct KeychainItem {
        var account: String
        /// 前の版が `kSecAttrGeneric` に平文で置いた手がかり（空なら nil）
        var legacyHint: Data?
        /// 手がかりを中身に包んだ版（版 2）の印がある
        var isEnveloped: Bool
    }

    private func keychainItems() -> [KeychainItem] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let items = result as? [[String: Any]] else { return [] }
        return items.compactMap { item in
            guard let account = item[kSecAttrAccount as String] as? String else { return nil }
            let generic = (item[kSecAttrGeneric as String] as? Data).flatMap { $0.isEmpty ? nil : $0 }
            return KeychainItem(account: account, legacyHint: generic,
                                isEnveloped: item[kSecAttrDescription as String] as? String == KeychainEnvelope.marker)
        }
    }

    /// 項目の中身（Vamos が置いた項目なので、確認なしで読める。Secure Enclave の鍵は使わない）
    private func itemData(_ id: UUID) -> Data? {
        var query = keychainQuery(id)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    /// 記録のないキーチェーンの項目を、手がかりから記録に戻す。手がかりのない古い項目は「不明なサイト」として一覧に出す
    /// （消さない。利用者が中身を見て消せる）。
    /// あわせて、前の版の項目を今の形へ移す（`migrateItem`）：属性に平文で置いた手がかりを中身へ包み直し、属性からは消す。
    /// 起動のたびに呼ぶ。移し終えた項目の中身は読まないので、ふだんの起動では属性を 1 回引くだけ
    /// - Parameter fallbackProfileID: 手がかりのない項目を置くプロファイル
    /// - Returns: 戻した数
    @discardableResult
    func recoverFromKeychain(fallbackProfileID: UUID, now: Date = Date()) -> Int {
        let known = Dictionary(storedEntries.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var recovered = 0
        orphanedAccounts = []
        for item in keychainItems() {
            guard let id = UUID(uuidString: item.account) else { continue }
            if let entry = known[id] {
                if item.legacyHint != nil || (!item.isEnveloped && entry.origin != Self.unknownOrigin) { migrateItem(id, entry: entry) }
                continue
            }
            // 記録にない項目：中身に包んだ手がかり、なければ前の版が属性に置いた手がかりから戻す
            let wrapped = itemData(id).flatMap { KeychainEnvelope.unwrap($0).hint }
            if let hintData = wrapped ?? item.legacyHint, let hint = try? JSONDecoder().decode(KeychainHint.self, from: hintData) {
                let entry = PasswordEntry(id: id, profileID: hint.profileID, origin: hint.origin, username: hint.username,
                                          createdAt: hint.createdAt, lastUsedAt: nil)
                storedEntries.append(entry)
                if item.legacyHint != nil || !item.isEnveloped { migrateItem(id, entry: entry) }
            } else {
                orphanedAccounts.append(id)
                storedEntries.append(PasswordEntry(id: id, profileID: fallbackProfileID, origin: Self.unknownOrigin, username: "", createdAt: now, lastUsedAt: nil))
            }
            recovered += 1
        }
        if recovered > 0 {
            logger.error("キーチェーンから \(recovered) 件の記録を戻した")
            // 起動時の付け替えのあとに戻した記録も、同じ起動のうちに先頭のプロファイルで見えるようにする
            if let adoptedProfiles { adoptOrphans(profiles: adoptedProfiles) }
            persist()
        }
        return recovered
    }

    /// 前の版の項目を今の形へ移す：中身を「手がかり＋暗号文」に包み直し、属性の手がかりを空にし、版の印を付ける。
    /// 1 項目を 1 回の SecItemUpdate で替えるので、途中で落ちても項目は前の形か今の形のどちらか（次の起動で続きを移す）。
    /// 何度呼んでも同じ（包んだものは包み直さない）。前の版の平文のパスワードは、公開鍵だけで閉じる（本人確認は要らない）
    private func migrateItem(_ id: UUID, entry: PasswordEntry) {
        guard let data = itemData(id) else { return }
        var secret = KeychainEnvelope.unwrap(data).secret
        if !PasswordSealer.isSealed(secret) {
            guard let plain = String(data: secret, encoding: .utf8), !plain.isEmpty, let sealed = try? sealer.seal(plain) else { return }
            secret = sealed
            if let index = storedEntries.firstIndex(where: { $0.id == id }), let fingerprint = sealer.fingerprint(plain),
               storedEntries[index].fingerprint != fingerprint {
                storedEntries[index].fingerprint = fingerprint
                persist(snapshot: false)
            }
        }
        let status = SecItemUpdate(keychainQuery(id) as CFDictionary, Self.envelopeUpdate(itemData(sealed: secret, entry: entry)) as CFDictionary)
        if status != errSecSuccess { logger.error("キーチェーンの項目を今の形へ移せない：\(status, privacy: .public)") }
    }

    /// 手がかりのない項目のサイト。本物のオリジンとは一致しないので、自動入力には使われない
    /// 保存する印（言語によらず同じ値。画面には displayHost で出す）
    nonisolated static let unknownOrigin = "不明なサイト"

    /// 今はないプロファイルの記録（状態を失ってプロファイルが作り直されたときなど）を、先頭のプロファイルで見えるようにする。
    /// 読むときだけ付け替え、ファイルの持ち主は書き換えない（元の状態を戻せば、元のプロファイルの記録に戻る）
    func adoptOrphans(profiles: [UUID]) {
        adoptedProfiles = profiles
        guard let first = profiles.first else { adoption = nil; return }
        let owners = Set(storedEntries.map(\.profileID)).union(storedNeverSave.map(\.profileID))
        let orphans = owners.subtracting(profiles)
        adoption = orphans.isEmpty ? nil : (first, orphans)
        onChange?()
    }

    private func adopted(_ entry: PasswordEntry) -> PasswordEntry {
        guard let adoption, adoption.orphans.contains(entry.profileID) else { return entry }
        var entry = entry
        entry.profileID = adoption.profile
        return entry
    }

    private func adopted(_ item: PasswordNeverSave) -> PasswordNeverSave {
        guard let adoption, adoption.orphans.contains(item.profileID) else { return item }
        return PasswordNeverSave(profileID: adoption.profile, origin: item.origin)
    }

    /// テスト用：そのサービス名の項目（パスワード、同じ名前に置いたパスキーの鍵、`<名前> Keys` の鍵）をすべて消す。
    /// 利用者の本物の項目には、Release・Debug のどちらの名前にも使えない
    nonisolated static func removeAllKeychainItems(service: String) {
        guard KeychainWipeGuard.allowsWipe(service: service) else { return }
        PasswordSealer.removeKeys(service: service)
        KeychainWipeGuard.deleteAll(service: service)
    }

    /// テスト用：そのサービス名の項目の数
    nonisolated static func keychainItemCount(service: String) -> Int {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return 0 }
        return (result as? [[String: Any]])?.count ?? 0
    }
}

/// キーチェーンの項目の中身の形（版 2）。手がかり（サイト・ユーザー名・持ち主の JSON）と暗号文を 1 つに包む（9.7、13 章）。
/// `VPH1` ＋ 手がかりの長さ（4 バイト、ビッグエンディアン）＋ 手がかり ＋ 暗号文（PasswordSealer の `VPW1…`）。
/// 中身はほかのアプリが読もうとすると macOS が確認を出す。属性（`kSecAttrGeneric` など）は確認なしで読めるので、手がかりは置かない。
/// 前の版の項目（暗号文だけ、または平文のパスワード）は、包んでいないものとして読む
nonisolated enum KeychainEnvelope {
    static let magic = Data("VPH1".utf8)
    /// 包んだ版の項目に付ける印（`kSecAttrDescription`）。起動のたびに中身を読まずに、移し終えたかを見分ける
    static let marker = "Vamos password v2"
    /// 手がかりの長さの上限（それより長いものは包んだものとみなさない）
    static let maxHint = 64 * 1024

    static func wrap(hint: Data, secret: Data) -> Data {
        let length = UInt32(hint.count)
        let prefix = Data([UInt8(length >> 24 & 0xFF), UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF)])
        return magic + prefix + hint + secret
    }

    /// 包んだものなら手がかりと暗号文。包んでいない前の版の中身なら、手がかりなしでそのまま返す。
    /// 形が合っても、手がかりが JSON でないか、残りが暗号文でなければ包んでいないものとみなす
    /// （前の版の平文のパスワードが、たまたま `VPH1` で始まっても取り違えない）
    static func unwrap(_ data: Data) -> (hint: Data?, secret: Data) {
        let bytes = [UInt8](data)
        let start = magic.count + 4
        guard bytes.count > start, Data(bytes[0..<magic.count]) == magic else { return (nil, data) }
        let length = bytes[magic.count..<start].reduce(0) { $0 << 8 | Int($1) }
        guard length <= maxHint, bytes.count >= start + length else { return (nil, data) }
        let hint = Data(bytes[start..<(start + length)])
        let secret = Data(bytes[(start + length)...])
        guard PasswordSealer.isSealed(secret), (try? JSONSerialization.jsonObject(with: hint)) is [String: Any] else { return (nil, data) }
        return (hint, secret)
    }
}
