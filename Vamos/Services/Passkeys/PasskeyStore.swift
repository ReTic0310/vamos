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
    private(set) var records: [PasskeyRecord] = []
    private let logger = Logger(subsystem: "Vamos", category: "Passkeys")
    static let defaultKeychainService = "Vamos Passkeys"
    /// キーチェーンの項目名（テストでは使い捨ての名前にして、利用者の鍵に触れない）
    let keychainService: String
    /// 変わった（設定の一覧を描き直す）
    var onChange: (() -> Void)?

    /// - Parameters:
    ///   - file: `nil` ならメモリの上だけ（テスト用）
    ///   - keychainService: キーチェーンの項目名
    init(file: URL?, keychainService: String = PasskeyStore.defaultKeychainService) {
        self.file = file
        self.keychainService = keychainService
        guard let file, let data = try? Data(contentsOf: file) else { return }
        do {
            records = try JSONDecoder().decode([PasskeyRecord].self, from: data)
        } catch {
            // 読めない記録を、次の保存で空の一覧に上書きしない（鍵は残るのに記録が消え、サイトに入れなくなる）。
            // 改名して残し、空の一覧で続ける
            let stamp = Int(Date().timeIntervalSince1970)
            let broken = file.deletingLastPathComponent().appending(path: "passkeys.broken-\(stamp).json")
            try? FileManager.default.moveItem(at: file, to: broken)
            logger.error("passkeys.json を読めず、\(broken.lastPathComponent, privacy: .public) として残した")
        }
    }

    func records(profileID: UUID) -> [PasskeyRecord] {
        records.filter { $0.profileID == profileID }
    }

    func records(profileID: UUID, rpID: String) -> [PasskeyRecord] {
        records.filter { $0.profileID == profileID && $0.rpID == rpID }
    }

    func add(_ record: PasskeyRecord) {
        records.append(record)
        save()
    }

    func delete(_ id: Data) {
        guard let record = records.first(where: { $0.id == id }) else { return }
        if record.storage == .keychain { Self.deleteKeychainKey(id, service: keychainService) }
        records.removeAll { $0.id == id }
        save()
    }

    /// プロファイルを消したとき
    func deleteAll(profileID: UUID) {
        for record in records(profileID: profileID) where record.storage == .keychain { Self.deleteKeychainKey(record.id, service: keychainService) }
        records.removeAll { $0.profileID == profileID }
        save()
    }

    private func save() {
        onChange?()
        guard let file else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(records)
            try data.write(to: file, options: .atomic)
        } catch {
            logger.error("パスキーの記録を保存できない：\(String(describing: error), privacy: .public)")
        }
    }

    // MARK: - 鍵

    /// 新しい鍵を作る。Secure Enclave を先に試し、だめならキーチェーンの通常の鍵にする（15 章の確認）
    static func makeKey(credentialID: Data, context: LAContext, service: String) throws -> (PasskeyRecord.Storage, P256.Signing.PublicKey) {
        if SecureEnclave.isAvailable {
            do {
                var error: Unmanaged<CFError>?
                guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                                                   [.privateKeyUsage, .userPresence], &error) else {
                    throw error!.takeRetainedValue() as Error
                }
                let key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access, authenticationContext: context)
                return (.secureEnclave(key.dataRepresentation), key.publicKey)
            } catch {
                Logger(subsystem: "Vamos", category: "Passkeys").error("Secure Enclave の鍵を作れない。キーチェーンに置く：\(String(describing: error), privacy: .public)")
            }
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

    private static func deleteKeychainKey(_ id: Data, service: String) {
        SecItemDelete(keychainQuery(id, service: service) as CFDictionary)
    }
}
