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
    nonisolated static let keychainService = "Vamos Passwords"

    private let file: URL?
    /// キーチェーンのサービス名。テストでは毎回別の名前にして、利用者の項目に触れない
    let service: String
    private(set) var entries: [PasswordEntry] = []
    private(set) var neverSave: [PasswordNeverSave] = []
    private let logger = Logger(subsystem: "Vamos", category: "Passwords")
    /// 変わった（設定の一覧を描き直す）
    var onChange: (() -> Void)?

    private struct Contents: Codable {
        var entries: [PasswordEntry]
        var neverSave: [PasswordNeverSave]
    }

    /// パスワードの暗号化（Secure Enclave）。テスト用のサービス名では、本人確認の要らないソフトウェアの鍵にする
    let sealer: PasswordSealer

    /// - Parameter file: `nil` ならメモリの上だけ（テスト用。キーチェーンは使う）
    init(file: URL?, service: String = keychainService, sealer: PasswordSealer? = nil) {
        self.file = file
        self.service = service
        self.sealer = sealer ?? PasswordSealer(service: service, mode: service == Self.keychainService && SecureEnclave.isAvailable ? .secureEnclave : .software)
        guard let file, let data = try? Data(contentsOf: file) else { return }
        do {
            let contents = try JSONDecoder().decode(Contents.self, from: data)
            entries = contents.entries
            neverSave = contents.neverSave
        } catch {
            // 読めない記録を、次の保存で空の一覧に上書きしない（キーチェーンのパスワードが宙に浮く）。改名して残し、空の一覧で続ける
            let stamp = Int(Date().timeIntervalSince1970)
            let broken = file.deletingLastPathComponent().appending(path: "passwords.broken-\(stamp).json")
            try? FileManager.default.moveItem(at: file, to: broken)
            logger.error("passwords.json を読めず、\(broken.lastPathComponent, privacy: .public) として残した")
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
        entries.first { $0.id == id }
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
            try storeSecret(password, account: entry.id)
        } catch {
            logger.error("パスワードをキーチェーンに置けない：\(String(describing: error), privacy: .public)")
            return nil
        }
        entries.append(entry)
        persist()
        return entry
    }

    @discardableResult
    func update(_ id: UUID, password: String) -> Bool {
        guard entry(id) != nil, !password.isEmpty else { return false }
        do {
            try storeSecret(password, account: id)
        } catch {
            logger.error("パスワードを更新できない：\(String(describing: error), privacy: .public)")
            return false
        }
        if let index = entries.firstIndex(where: { $0.id == id }) { entries[index].fingerprint = sealer.fingerprint(password) }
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
        try? storeSecret(plain, account: id)
        if let index = entries.firstIndex(where: { $0.id == id }) {
            let fingerprint = sealer.fingerprint(plain)
            if entries[index].fingerprint != fingerprint {
                entries[index].fingerprint = fingerprint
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
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].lastUsedAt = date
        persist()
    }

    func delete(_ id: UUID) {
        guard entry(id) != nil else { return }
        SecItemDelete(keychainQuery(id) as CFDictionary)
        entries.removeAll { $0.id == id }
        persist()
    }

    /// プロファイルを消したとき。パスワードと「保存しない」の一覧も消す
    func deleteAll(profileID: UUID) {
        for entry in entries(profileID: profileID) { SecItemDelete(keychainQuery(entry.id) as CFDictionary) }
        entries.removeAll { $0.profileID == profileID }
        neverSave.removeAll { $0.profileID == profileID }
        persist()
    }

    // MARK: このサイトでは保存しない

    func isNeverSave(profileID: UUID, origin: PasswordOrigin) -> Bool {
        neverSave.contains(PasswordNeverSave(profileID: profileID, origin: origin.description))
    }

    func addNeverSave(profileID: UUID, origin: PasswordOrigin) {
        let item = PasswordNeverSave(profileID: profileID, origin: origin.description)
        guard !neverSave.contains(item) else { return }
        neverSave.append(item)
        persist()
    }

    func removeNeverSave(_ item: PasswordNeverSave) {
        neverSave.removeAll { $0 == item }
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
        guard let file else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(Contents(entries: entries, neverSave: neverSave))
            try data.write(to: file, options: .atomic)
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

    private func storeSecret(_ password: String, account id: UUID) throws {
        let data = try sealer.seal(password)
        let update: [String: Any] = [kSecValueData as String: data]
        var status = SecItemUpdate(keychainQuery(id) as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var query = keychainQuery(id)
            query[kSecValueData as String] = data
            query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            query[kSecAttrLabel as String] = service
            status = SecItemAdd(query as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    /// テスト用：そのサービス名の項目をすべて消す。利用者の本物の項目（`keychainService`）には使えない
    nonisolated static func removeAllKeychainItems(service: String) {
        guard service != keychainService else { return }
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
