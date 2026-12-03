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
    /// 見える記録（持ち主のない記録は、先頭のプロファイルのものとして見せる）
    var entries: [PasswordEntry] { storedEntries.map(adopted) }
    var neverSave: [PasswordNeverSave] { storedNeverSave.map(adopted) }
    private let logger = Logger(subsystem: "Vamos", category: "Passwords")
    /// 変わった（設定の一覧を描き直す）
    var onChange: (() -> Void)?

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
            try storeSecret(password, entry: entry)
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
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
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

    func markUsed(_ id: UUID, at date: Date = Date()) {
        guard let index = storedEntries.firstIndex(where: { $0.id == id }) else { return }
        storedEntries[index].lastUsedAt = date
        persist()
    }

    func delete(_ id: UUID) {
        guard entry(id) != nil else { return }
        SecItemDelete(keychainQuery(id) as CFDictionary)
        storedEntries.removeAll { $0.id == id }
        persist()
    }

    /// プロファイルを消したとき。パスワードと「保存しない」の一覧も消す。
    /// 持ち主のない記録（読むときだけ付け替えたもの）は消さない（元の状態を戻せば、まだ元のプロファイルで使う）
    func deleteAll(profileID: UUID) {
        for entry in storedEntries where entry.profileID == profileID { SecItemDelete(keychainQuery(entry.id) as CFDictionary) }
        storedEntries.removeAll { $0.profileID == profileID }
        storedNeverSave.removeAll { $0.profileID == profileID }
        persist()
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

    /// Apple のパスワードアプリが書き出した CSV を、選んだプロファイルへ入れる。同じサイト・ユーザー名のものは今あるほうを残す
    func importCSV(_ parsed: PasswordCSV.Parsed, into profileID: UUID, now: Date = Date()) -> ImportResult {
        var result = ImportResult(skipped: parsed.skipped)
        var seen = Set(entries(profileID: profileID).map { "\($0.origin)\n\($0.username)" })
        for item in parsed.items {
            guard let origin = item.origin else { result.skipped += 1; continue }
            let key = "\(origin.description)\n\(item.username)"
            guard !seen.contains(key) else { result.duplicates += 1; continue }
            seen.insert(key)
            if save(profileID: profileID, origin: origin, username: item.username, password: item.password, now: now) != nil {
                result.added += 1
            } else {
                result.skipped += 1
            }
        }
        return result
    }

    // MARK: 保存とキーチェーン

    private func persist() {
        onChange?()
        guard let file, !isReadOnly else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(Contents(entries: storedEntries, neverSave: storedNeverSave))
            try DurableFile.write(data, to: file)
            snapshots?.take(data, at: Date())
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

    /// キーチェーンの項目に添える、秘密でない手がかり（`kSecAttrGeneric`）。passwords.json を失っても、ここから記録を作り直せる
    private struct KeychainHint: Codable {
        var profileID: UUID
        var origin: String
        var username: String
        var createdAt: Date
    }

    private func hint(_ entry: PasswordEntry) -> Data {
        (try? JSONEncoder().encode(KeychainHint(profileID: entry.profileID, origin: entry.origin, username: entry.username, createdAt: entry.createdAt))) ?? Data()
    }

    private func storeSecret(_ password: String, entry: PasswordEntry) throws {
        let data = try sealer.seal(password)
        let update: [String: Any] = [kSecValueData as String: data, kSecAttrGeneric as String: hint(entry)]
        var status = SecItemUpdate(keychainQuery(entry.id) as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var query = keychainQuery(entry.id)
            query[kSecValueData as String] = data
            query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            query[kSecAttrLabel as String] = service
            query[kSecAttrGeneric as String] = hint(entry)
            status = SecItemAdd(query as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    // MARK: 記録を失ったときの立て直し

    /// キーチェーンにある項目（アカウントと手がかり）。パスワードそのものは読まない
    private func keychainItems() -> [(account: String, hint: Data?)] {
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
            return (account, item[kSecAttrGeneric as String] as? Data)
        }
    }

    /// 記録のないキーチェーンの項目を、手がかりから記録に戻す。手がかりのない古い項目は「不明なサイト」として一覧に出す
    /// （消さない。利用者が中身を見て消せる）。記録にあって手がかりのない項目には、手がかりを足しておく。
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
                if item.hint == nil {
                    SecItemUpdate(keychainQuery(id) as CFDictionary, [kSecAttrGeneric as String: hint(entry)] as CFDictionary)
                }
                continue
            }
            if let data = item.hint, let hint = try? JSONDecoder().decode(KeychainHint.self, from: data) {
                storedEntries.append(PasswordEntry(id: id, profileID: hint.profileID, origin: hint.origin, username: hint.username, createdAt: hint.createdAt, lastUsedAt: nil))
            } else {
                orphanedAccounts.append(id)
                storedEntries.append(PasswordEntry(id: id, profileID: fallbackProfileID, origin: Self.unknownOrigin, username: "", createdAt: now, lastUsedAt: nil))
            }
            recovered += 1
        }
        if recovered > 0 {
            logger.error("キーチェーンから \(recovered) 件の記録を戻した")
            persist()
        }
        return recovered
    }

    /// 手がかりのない項目のサイト。本物のオリジンとは一致しないので、自動入力には使われない
    /// 保存する印（言語によらず同じ値。画面には displayHost で出す）
    nonisolated static let unknownOrigin = "不明なサイト"

    /// 今はないプロファイルの記録（状態を失ってプロファイルが作り直されたときなど）を、先頭のプロファイルで見えるようにする。
    /// 読むときだけ付け替え、ファイルの持ち主は書き換えない（元の状態を戻せば、元のプロファイルの記録に戻る）
    func adoptOrphans(profiles: [UUID]) {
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

    /// テスト用：そのサービス名の項目をすべて消す。利用者の本物の項目には、Release・Debug のどちらの名前にも使えない
    nonisolated static func removeAllKeychainItems(service: String) {
        guard KeychainWipeGuard.allowsWipe(service: service) else { return }
        PasswordSealer.removeKeys(service: service)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let items = result as? [[String: Any]] else { return }
        for item in items {
            guard let account = item[kSecAttrAccount as String] as? String else { continue }
            SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                           kSecAttrAccount as String: account] as CFDictionary)
        }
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
