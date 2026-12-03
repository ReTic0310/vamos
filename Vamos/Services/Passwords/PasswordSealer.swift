import CryptoKit
import Foundation
import LocalAuthentication
import Security
import os

/// 項目をまとめて消す（テストの片付け）前の確かめ（9.6、9.7）。利用者の本物の項目のサービス名には、どのビルドでも使わせない。
/// 配布版（Release）の名前は、Debug のビルドからも必ず断る。Debug の名前も断る（テストは毎回、使い捨ての名前を渡す）
enum KeychainWipeGuard {
    /// 配布版の項目名（パスワード・その鍵・パスキー）
    nonisolated static let releaseServices = ["Vamos Passwords", "Vamos Passkeys"]
    /// 開発版の項目名
    nonisolated static let debugServices = ["Vamos Passwords Debug", "Vamos Passkeys Debug"]

    /// 消してよいサービス名か。本物の名前とその鍵の名前（「 Keys」を付けたもの）は断る
    nonisolated static func allowsWipe(service: String) -> Bool {
        let base = service.hasSuffix(" Keys") ? String(service.dropLast(" Keys".count)) : service
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return !(releaseServices + debugServices).contains { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
    }

    /// そのサービス名の汎用パスワードの項目を、すべて消す（テストの片付け）。ファイルのキーチェーンでは SecItemDelete が
    /// 1 回に 1 項目しか消さないことがあるので、無くなるまで繰り返す（回数に上限を置く）。消してよい名前かは呼ぶ側が確かめる
    static func deleteAll(service: String, limit: Int = 10_000) {
        guard allowsWipe(service: service) else { return }
        let query = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] as CFDictionary
        var count = 0
        while count < limit, SecItemDelete(query) == errSecSuccess { count += 1 }
    }
}

/// パスワードの暗号化（9.7）。キーチェーンには暗号文だけを置く。
/// - 暗号化：Secure Enclave の鍵（取り出せない。使うたびに本人確認が要る）の公開鍵と、毎回作る一時鍵で鍵を共有し、AES-GCM で閉じる。
///   公開鍵しか使わないので、保存に本人確認は要らない
/// - 復号：Secure Enclave の秘密鍵での鍵共有が要るので、本人確認を通した LAContext がないと開けない（アプリの中の確認ではなく、
///   チップが守る）。キーチェーンの項目を読めても、この Mac の Secure Enclave と持ち主の Touch ID なしでは中身は出ない
/// - 「保存済みと同じパスワードか」は、復号せずに鍵つきハッシュ（HMAC）で比べる
@MainActor
final class PasswordSealer {
    enum Mode: Sendable {
        /// Secure Enclave（普段）
        case secureEnclave
        /// ソフトウェアの鍵（テスト用。本人確認なしで開ける）
        case software
    }

    enum Failure: Error { case unavailable, malformed, authentication }

    nonisolated private static let magic = Data("VPW1".utf8)
    private let mode: Mode
    /// ソフトウェアの鍵でも、開くには本人確認を通した LAContext を求める（Secure Enclave のない Mac の、ふだんの保存先。
    /// チップではなく Vamos の中の確認が守るので、Secure Enclave より弱い。設定のパスワードの画面で知らせる）
    private let requiresContext: Bool
    private let service: String
    private let logger = Logger(subsystem: "Vamos", category: "Passwords")
    private var softwareKey: P256.KeyAgreement.PrivateKey?
    private var cachedPublicKey: P256.KeyAgreement.PublicKey?
    private var cachedFingerprintKey: SymmetricKey?

    /// - Parameter service: キーチェーンのサービス名（パスワードと同じ。鍵は別のアカウント名で置く）
    init(service: String, mode: Mode = SecureEnclave.isAvailable ? .secureEnclave : .software, requiresContext: Bool = false) {
        self.service = service
        self.mode = mode
        self.requiresContext = requiresContext || mode == .secureEnclave
        if mode == .software {
            // 同じサービス名なら、作り直したストアでも開けるように鍵を残す（テスト用のサービス名だけで使う）
            if let raw = try? loadItem(account: Self.softwareAccount), let key = try? P256.KeyAgreement.PrivateKey(rawRepresentation: raw) {
                softwareKey = key
            } else {
                let key = P256.KeyAgreement.PrivateKey()
                try? storeItem(key.rawRepresentation, account: Self.softwareAccount)
                softwareKey = key
            }
        }
    }

    // MARK: 閉じる・開く

    func seal(_ password: String) throws -> Data {
        let publicKey = try sealingPublicKey()
        let ephemeral = P256.KeyAgreement.PrivateKey()
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: publicKey)
        let key = Self.derive(shared, ephemeral: ephemeral.publicKey)
        let box = try AES.GCM.seal(Data(password.utf8), using: key)
        guard let combined = box.combined else { throw Failure.malformed }
        return Self.magic + ephemeral.publicKey.x963Representation + combined
    }

    /// 鍵をチップ（Secure Enclave）が守っているか
    var isHardwareProtected: Bool { mode == .secureEnclave }

    /// 閉じたものか（この形式でなければ、以前の平文の項目）
    nonisolated static func isSealed(_ data: Data) -> Bool {
        data.count > magic.count + 65 && data.prefix(magic.count) == magic
    }

    /// 開く。`context` は本人確認を済ませたもの（Secure Enclave のとき）
    func open(_ data: Data, context: LAContext?) throws -> String {
        guard Self.isSealed(data) else { throw Failure.malformed }
        let body = data.dropFirst(Self.magic.count)
        let ephemeral = try P256.KeyAgreement.PublicKey(x963Representation: body.prefix(65))
        let shared: SharedSecret
        switch mode {
        case .software:
            if requiresContext, context == nil { throw Failure.authentication }
            guard let softwareKey else { throw Failure.unavailable }
            shared = try softwareKey.sharedSecretFromKeyAgreement(with: ephemeral)
        case .secureEnclave:
            guard let context else { throw Failure.authentication }
            let blob = try loadItem(account: Self.enclaveAccount)
            let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: blob, authenticationContext: context)
            shared = try key.sharedSecretFromKeyAgreement(with: ephemeral)
        }
        let box = try AES.GCM.SealedBox(combined: body.dropFirst(65))
        let plain = try AES.GCM.open(box, using: Self.derive(shared, ephemeral: ephemeral))
        guard let text = String(data: plain, encoding: .utf8) else { throw Failure.malformed }
        return text
    }

    nonisolated private static func derive(_ shared: SharedSecret, ephemeral: P256.KeyAgreement.PublicKey) -> SymmetricKey {
        shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: ephemeral.x963Representation,
                                       sharedInfo: Data("Vamos password v1".utf8), outputByteCount: 32)
    }

    // MARK: 同じパスワードかの比べ（復号しない）

    func fingerprint(_ password: String) -> String? {
        guard let key = try? fingerprintKey() else { return nil }
        let mac = HMAC<SHA256>.authenticationCode(for: Data(password.utf8), using: key)
        return Data(mac).base64EncodedString()
    }

    // MARK: 鍵

    private static let enclaveAccount = "sealing-key"
    private static let fingerprintAccount = "fingerprint-key"
    private static let softwareAccount = "software-key"

    private func sealingPublicKey() throws -> P256.KeyAgreement.PublicKey {
        if let cachedPublicKey { return cachedPublicKey }
        let publicKey: P256.KeyAgreement.PublicKey
        switch mode {
        case .software:
            guard let softwareKey else { throw Failure.unavailable }
            publicKey = softwareKey.publicKey
        case .secureEnclave:
            if let blob = try? loadItem(account: Self.enclaveAccount) {
                // 公開鍵を取り出すだけなら本人確認は要らない
                let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: blob)
                publicKey = key.publicKey
            } else {
                let access = try KeyAccess.make([.privateKeyUsage, .userPresence])
                let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access)
                try storeItem(key.dataRepresentation, account: Self.enclaveAccount)
                publicKey = key.publicKey
            }
        }
        cachedPublicKey = publicKey
        return publicKey
    }

    private func fingerprintKey() throws -> SymmetricKey {
        if let cachedFingerprintKey { return cachedFingerprintKey }
        let key: SymmetricKey
        if let data = try? loadItem(account: Self.fingerprintAccount), data.count == 32 {
            key = SymmetricKey(data: data)
        } else {
            key = SymmetricKey(size: .bits256)
            try storeItem(key.withUnsafeBytes { Data($0) }, account: Self.fingerprintAccount)
        }
        cachedFingerprintKey = key
        return key
    }

    private func query(account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "\(service) Keys", kSecAttrAccount as String: account]
    }

    private func loadItem(account: String) throws -> Data {
        var q = query(account: account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        return data
    }

    private func storeItem(_ data: Data, account: String) throws {
        var q = query(account: account)
        q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(q as CFDictionary, nil)
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    /// テスト用：鍵の項目（`<サービス名> Keys` のすべてのアカウント）を消す（利用者の本物には、Release・Debug のどちらの名前にも使えない）
    nonisolated static func removeKeys(service: String) {
        guard KeychainWipeGuard.allowsWipe(service: service) else { return }
        KeychainWipeGuard.deleteAll(service: "\(service) Keys")
    }
}

/// Secure Enclave の鍵の使い方の決まり（パスワードとパスキーで共通）
nonisolated enum KeyAccess {
    /// この端末に限り、ロック中は使えない決まりを作る
    static func make(_ flags: SecAccessControlCreateFlags) throws -> SecAccessControl {
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, flags, &error) else {
            throw failure(error)
        }
        return access
    }

    /// 作れなかったわけ。Security が理由を返さなかったときも、落とさずに投げる
    static func failure(_ error: Unmanaged<CFError>?) -> Error {
        error.map { $0.takeRetainedValue() as Error } ?? CocoaError(.featureUnsupported)
    }
}
