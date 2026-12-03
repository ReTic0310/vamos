import CryptoKit
import Foundation
import LocalAuthentication
import Security
import os

/// 保存したパスキー 1 件（9.6）。プロファイルごとに分ける
struct PasskeyRecord: Codable, Equatable, Identifiable, Sendable {
    enum Storage: Codable, Equatable, Sendable {
        /// Secure Enclave の鍵（この Mac の Secure Enclave でしか戻せない、暗号化された表現）
        case secureEnclave(Data)
        /// キーチェーンに置いた通常の P-256 鍵（Secure Enclave が使えないとき）
        case keychain
    }

    /// 資格情報 ID
    var id: Data
    var profileID: UUID
    var rpID: String
    var userHandle: Data
    var userName: String
    var userDisplayName: String
    var createdAt: Date
    /// 公開鍵（X9.63）
    var publicKey: Data
    var storage: Storage
}

/// パスキーの記録と鍵（9.6）。記録は `passkeys.json`、鍵は Secure Enclave（使えなければキーチェーン）
@MainActor
final class PasskeyStore {
    private let file: URL?
    /// ファイルに書く記録。持ち主のプロファイルは書き換えない（`adoptOrphans` は読むときだけ付け替える）
    private var stored: [PasskeyRecord] = []
    /// 持ち主のプロファイルがない記録を見せるプロファイルと、起動したときになかった持ち主（`adoptOrphans`）。
    /// 起動のあとで作ったプロファイルの記録は付け替えない
    private var adoption: (profile: UUID, orphans: Set<UUID>)?
    /// 見える記録（持ち主のない記録は、先頭のプロファイルのものとして見せる）
    var records: [PasskeyRecord] {
        guard let adoption else { return stored }
        return stored.map { record in
            guard adoption.orphans.contains(record.profileID) else { return record }
            var record = record
            record.profileID = adoption.profile
            return record
        }
    }
    private let logger = Logger(subsystem: "Vamos", category: "Passkeys")
    #if DEBUG
    static let defaultKeychainService = "Vamos Passkeys Debug"
    #else
    static let defaultKeychainService = "Vamos Passkeys"
    #endif
    /// キーチェーンの項目名（テストでは使い捨ての名前にして、利用者の鍵に触れない）
    let keychainService: String
    /// 変わった（設定の一覧を描き直す）
    var onChange: (() -> Void)?

    /// 世代の控え（`backups/passkeys-<日時>.json`）。Secure Enclave の鍵はこの記録の中にしかないので、書くたびに置く
    private let snapshots: Snapshots?
    /// 読めなかったファイルを残せなかった。上書きしないよう、この起動では書かない
    private(set) var isReadOnly = false
    /// 起動時に画面へ出す知らせ（控えから読んだなど）
    private(set) var notice: String?

    /// - Parameters:
    ///   - file: `nil` ならメモリの上だけ（テスト用）
    ///   - keychainService: キーチェーンの項目名
    init(file: URL?, keychainService: String = PasskeyStore.defaultKeychainService) {
        self.file = file
        self.keychainService = keychainService
        snapshots = file.map { Snapshots(directory: $0.deletingLastPathComponent().appending(path: "backups", directoryHint: .isDirectory), name: "passkeys") }
        guard let file else { return }
        if DurableFile.exists(file) {
            if let records = (try? Data(contentsOf: file)).flatMap({ try? JSONDecoder().decode([PasskeyRecord].self, from: $0) }) {
                stored = records
                return
            }
            // 読めない記録を、次の保存で空の一覧に上書きしない（鍵は残るのに記録が消え、サイトに入れなくなる）。
            // 改名して残す。残せなければ、この起動では書かない
            if let broken = DurableFile.moveAside(file) {
                logger.error("passkeys.json を読めず、\(broken.lastPathComponent, privacy: .public) として残した")
            } else {
                isReadOnly = true
                logger.error("passkeys.json を読めず、残すこともできない。この起動では書かない")
            }
        }
        // 世代の控えのうち、読める一番新しいものから戻す
        for snapshot in snapshots?.list() ?? [] {
            guard let records = (try? Data(contentsOf: snapshot)).flatMap({ try? JSONDecoder().decode([PasskeyRecord].self, from: $0) }) else { continue }
            stored = records
            notice = String(localized: "パスキーの記録を読めなかったため、控えから戻しました。")
            logger.error("パスキーの記録を控え \(snapshot.lastPathComponent, privacy: .public) から戻した")
            if !isReadOnly { save() }
            return
        }
    }

    /// 今はないプロファイルの記録（状態を失ってプロファイルが作り直されたときなど）を、先頭のプロファイルで見えるようにする。
    /// 読むときだけ付け替え、ファイルの持ち主は書き換えない（元の状態を戻せば、元のプロファイルの記録に戻る）
    func adoptOrphans(profiles: [UUID]) {
        guard let first = profiles.first else { adoption = nil; return }
        let orphans = Set(stored.map(\.profileID)).subtracting(profiles)
        adoption = orphans.isEmpty ? nil : (first, orphans)
        onChange?()
    }

    /// そのプロファイルが持ち主の記録の数（プロファイルを消すと消える数。読むときだけ付け替えたものは数えない）
    func ownedCount(profileID: UUID) -> Int {
        stored.count { $0.profileID == profileID }
    }

    func records(profileID: UUID) -> [PasskeyRecord] {
        records.filter { $0.profileID == profileID }
    }

    func records(profileID: UUID, rpID: String) -> [PasskeyRecord] {
        records.filter { $0.profileID == profileID && $0.rpID == rpID }
    }

    /// 記録を足して書く。書けなければ（ディスクが一杯・書けない権限・この起動では書かない）足さずに false を返す。
    /// Secure Enclave の鍵はこの記録の中にしかないので、書けないまま成功にすると終了で鍵を失う
    @discardableResult
    func add(_ record: PasskeyRecord) -> Bool {
        let before = stored
        stored.append(record)
        guard save() else {
            stored = before
            onChange?()
            return false
        }
        return true
    }

    /// 書けなければ消さずに false を返す（記録とキーチェーンの鍵を食い違わせない）
    @discardableResult
    func delete(_ id: Data) -> Bool {
        guard let record = stored.first(where: { $0.id == id }) else { return false }
        let before = stored
        stored.removeAll { $0.id == id }
        guard save() else {
            stored = before
            onChange?()
            return false
        }
        // 記録から消せてから鍵を消す（記録が残ったまま鍵だけ消えると、そのパスキーは使えないのに一覧に残る）
        if record.storage == .keychain { Self.deleteKeychainKey(id, service: keychainService) }
        // 世代の控えからも除く。Secure Enclave の鍵の表現は記録の中にしかないので、控えに残すと、戻せば消したパスキーでまた入れる
        scrubSnapshots { $0.id == id }
        return true
    }

    /// プロファイルを消したとき。持ち主のない記録（読むときだけ付け替えたもの）は消さない
    @discardableResult
    func deleteAll(profileID: UUID) -> Bool {
        let removed = stored.filter { $0.profileID == profileID }
        guard !removed.isEmpty else { return true }
        let before = stored
        stored.removeAll { $0.profileID == profileID }
        guard save() else {
            stored = before
            onChange?()
            return false
        }
        for record in removed where record.storage == .keychain { Self.deleteKeychainKey(record.id, service: keychainService) }
        scrubSnapshots { $0.profileID == profileID }
        return true
    }

    /// 世代の控えから、消した記録（`removed` に当たるもの）を除いて書き直す。今の中身の控えは `save` が直前に置いたので残る。
    /// 読めない控えは、消した記録が残っているかもしれないので消す
    private func scrubSnapshots(removed: (PasskeyRecord) -> Bool) {
        guard let snapshots, !isReadOnly else { return }
        snapshots.rewriteAll { data in
            guard let data, var records = try? JSONDecoder().decode([PasskeyRecord].self, from: data) else { return .remove }
            let before = records.count
            records.removeAll(where: removed)
            guard records.count != before else { return .keep }
            guard let rewritten = try? JSONEncoder().encode(records) else { return .remove }
            return .replace(rewritten)
        }
    }

    /// passkeys.json と控えに書く。書けたか（メモリの上だけのときは true）
    @discardableResult
    private func save() -> Bool {
        onChange?()
        guard let file else { return true }
        guard !isReadOnly else {
            logger.error("passkeys.json を書けない起動なので、パスキーの記録を保存しない")
            return false
        }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(stored)
            try DurableFile.write(data, to: file)
            snapshots?.take(data, at: Date())
            return true
        } catch {
            logger.error("パスキーの記録を保存できない：\(String(describing: error), privacy: .public)")
            return false
        }
    }

    // MARK: - 鍵

    /// Secure Enclave の鍵を作る（使うたびに本人確認が要る鍵）
    typealias EnclaveKeyMaker = (LAContext) throws -> (Data, P256.Signing.PublicKey)

    static let secureEnclaveKey: EnclaveKeyMaker = { context in
        let access = try KeyAccess.make([.privateKeyUsage, .userPresence])
        let key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access, authenticationContext: context)
        return (key.dataRepresentation, key.publicKey)
    }

    /// 新しい鍵を作る（9.6、15 章）。Secure Enclave のある Mac では必ずそこに作り、作れなければ失敗にする
    /// （守りの弱いキーチェーンの鍵へ黙って落とさない）。Secure Enclave のない Mac だけ、キーチェーンの通常の鍵にする
    /// （使う前に Vamos が Touch ID かパスワードで本人確認をする。設定のパスワードの画面で知らせる）
    static func makeKey(credentialID: Data, context: LAContext, service: String,
                        enclaveAvailable: Bool = SecureEnclave.isAvailable,
                        makeEnclaveKey: EnclaveKeyMaker = secureEnclaveKey) throws -> (PasskeyRecord.Storage, P256.Signing.PublicKey) {
        if enclaveAvailable {
            let (blob, publicKey) = try makeEnclaveKey(context)
            return (.secureEnclave(blob), publicKey)
        }
        let key = P256.Signing.PrivateKey()
        try storeKeychainKey(key.rawRepresentation, id: credentialID, service: service)
        return (.keychain, key.publicKey)
    }

    /// 署名（DER）。呼ぶ前に `context` で本人確認を済ませておく
    static func sign(_ data: Data, with record: PasskeyRecord, context: LAContext, service: String = defaultKeychainService) throws -> Data {
        switch record.storage {
        case .secureEnclave(let blob):
            let key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: blob, authenticationContext: context)
            return try key.signature(for: data).derRepresentation
        case .keychain:
            let raw = try loadKeychainKey(record.id, service: service)
            let key = try P256.Signing.PrivateKey(rawRepresentation: raw)
            return try key.signature(for: data).derRepresentation
        }
    }

    private static func keychainQuery(_ id: Data, service: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Base64URL.encode(id),
        ]
    }

    private static func storeKeychainKey(_ raw: Data, id: Data, service: String) throws {
        var query = keychainQuery(id, service: service)
        query[kSecValueData as String] = raw
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    private static func loadKeychainKey(_ id: Data, service: String) throws -> Data {
        var query = keychainQuery(id, service: service)
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        return data
    }

    /// 記録にできなかった新しい鍵を捨てる。Secure Enclave の鍵は記録の中の表現しかないので、手放せば使えなくなる
    static func discardKey(_ id: Data, storage: PasskeyRecord.Storage, service: String) {
        if storage == .keychain { deleteKeychainKey(id, service: service) }
    }

    private static func deleteKeychainKey(_ id: Data, service: String) {
        SecItemDelete(keychainQuery(id, service: service) as CFDictionary)
    }
}
