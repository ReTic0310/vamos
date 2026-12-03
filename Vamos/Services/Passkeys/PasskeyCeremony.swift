import CryptoKit
import Foundation

/// ページから届いたパスキーの依頼（ページ側のスクリプトが、バイト列を base64url にして送る）。
/// 中身はすべて攻撃者が作れるものとして扱う（N-03）
struct PasskeyRequest: Equatable {
    enum Kind: String { case create, get }

    var kind: Kind
    var challenge: Data
    /// `rp.id`（作成）か `rpId`（認証）。なければページのホスト名
    var rpID: String?
    var userID: Data?
    var userName = ""
    var userDisplayName = ""
    /// 作成：`pubKeyCredParams` の alg
    var algorithms: [Int] = []
    /// 作成：`excludeCredentials`
    var exclude: [Data] = []
    /// 認証：`allowCredentials`
    var allow: [Data] = []

    /// サイトが渡すアカウントの名前を、確認や一覧に出せる形にする。改行・制御文字・書式の文字（向きを変える文字など）を除き、
    /// 64 文字までにする（ページが確認の文に行を足して、ブラウザの言葉のように見せない）
    static func displayName(_ raw: String?) -> String {
        let kept = (raw ?? "").unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) }
        return String(String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespaces).prefix(64))
    }

    init?(_ body: Any?) {
        guard let body = body as? [String: Any], let kind = (body["type"] as? String).flatMap(Kind.init(rawValue:)),
              let options = body["publicKey"] as? [String: Any],
              let challenge = (options["challenge"] as? String).flatMap(Base64URL.decode), !challenge.isEmpty, challenge.count <= 1024 else { return nil }
        self.kind = kind
        self.challenge = challenge
        func ids(_ key: String) -> [Data] {
            (options[key] as? [Any] ?? []).prefix(64).compactMap { ($0 as? [String: Any])?["id"] as? String }.compactMap(Base64URL.decode)
        }
        switch kind {
        case .create:
            let rp = options["rp"] as? [String: Any]
            rpID = rp?["id"] as? String
            let user = options["user"] as? [String: Any]
            userID = (user?["id"] as? String).flatMap(Base64URL.decode)
            userName = Self.displayName(user?["name"] as? String)
            userDisplayName = Self.displayName(user?["displayName"] as? String)
            algorithms = (options["pubKeyCredParams"] as? [Any] ?? []).compactMap { ($0 as? [String: Any])?["alg"] as? Int }
            exclude = ids("excludeCredentials")
        case .get:
            rpID = options["rpId"] as? String
            allow = ids("allowCredentials")
        }
        if rpID?.isEmpty == true { rpID = nil }
    }
}

/// ページへ返す失敗（DOMException の名前）
enum PasskeyFailure: String, Error {
    case notAllowed = "NotAllowedError"
    case invalidState = "InvalidStateError"
    case notSupported = "NotSupportedError"
    case security = "SecurityError"

    var message: String {
        switch self {
        case .notAllowed: "The operation either timed out or was not allowed."
        case .invalidState: "The authenticator already contains one of the credentials."
        case .notSupported: "The authenticator does not support any of the requested algorithms."
        case .security: "The relying party ID is not valid for this origin."
        }
    }

    var reply: [String: Any] { ["error": rawValue, "message": message] }
}

/// 作成と認証の手順のうち、画面と鍵の置き場によらない部分（9.6）
enum PasskeyCeremony {
    /// 作成の前の検査。通れば使う `rpID`
    static func validateCreate(_ request: PasskeyRequest, host: String, existing: [PasskeyRecord]) -> Result<String, PasskeyFailure> {
        let rpID = (request.rpID ?? host).lowercased()
        guard WebAuthn.isValid(rpID: rpID, forHost: host) else { return .failure(.security) }
        guard let userID = request.userID, !userID.isEmpty, userID.count <= 64 else { return .failure(.notAllowed) }
        guard request.algorithms.contains(WebAuthn.es256) else { return .failure(.notSupported) }
        // 手持ちの資格情報が除外の一覧にあれば作らない
        if isExcluded(request, rpID: rpID, existing: existing) { return .failure(.invalidState) }
        return .success(rpID)
    }

    /// 手持ちの資格情報が `excludeCredentials` にあるか。利用者の同意（確認）を取ってから調べる
    /// （同意なしに InvalidStateError を返すと、サイトが黙って「この端末にこの資格情報があるか」を調べられる。WebAuthn の authenticatorMakeCredential 手順 3）
    static func isExcluded(_ request: PasskeyRequest, rpID: String, existing: [PasskeyRecord]) -> Bool {
        let mine = Set(existing.filter { $0.rpID == rpID }.map(\.id))
        return request.exclude.contains(where: mine.contains)
    }

    /// 作成の応答（`fmt: "none"`、署名カウンタ 0、利用者の存在と本人確認のフラグ）
    static func registrationReply(rpID: String, origin: String, challenge: Data, credentialID: Data, publicKey: P256.Signing.PublicKey) -> [String: Any] {
        let clientData = WebAuthn.clientDataJSON(type: "webauthn.create", challenge: challenge, origin: origin)
        let authData = WebAuthn.authenticatorData(rpID: rpID, flags: [.userPresent, .userVerified], credentialID: credentialID, publicKey: publicKey)
        return [
            "id": Base64URL.encode(credentialID),
            "clientDataJSON": Base64URL.encode(clientData),
            "attestationObject": Base64URL.encode(WebAuthn.attestationObject(authenticatorData: authData)),
            "authenticatorData": Base64URL.encode(authData),
            "publicKey": Base64URL.encode(publicKey.derRepresentation),
            "publicKeyAlgorithm": WebAuthn.es256,
            "transports": ["internal"],
        ]
    }

    /// 認証の候補。`rpID` とプロファイルが一致し、`allowCredentials` があればそれに含まれるもの
    static func candidates(_ request: PasskeyRequest, host: String, records: [PasskeyRecord]) -> Result<(String, [PasskeyRecord]), PasskeyFailure> {
        let rpID = (request.rpID ?? host).lowercased()
        guard WebAuthn.isValid(rpID: rpID, forHost: host) else { return .failure(.security) }
        var found = records.filter { $0.rpID == rpID }
        if !request.allow.isEmpty { found = found.filter { request.allow.contains($0.id) } }
        return found.isEmpty ? .failure(.notAllowed) : .success((rpID, found))
    }

    /// 認証の応答。`sign` は `authenticatorData || SHA-256(clientDataJSON)` に署名して DER を返す
    static func assertionReply(rpID: String, origin: String, challenge: Data, record: PasskeyRecord, sign: (Data) throws -> Data) throws -> [String: Any] {
        let clientData = WebAuthn.clientDataJSON(type: "webauthn.get", challenge: challenge, origin: origin)
        let authData = WebAuthn.authenticatorData(rpID: rpID, flags: [.userPresent, .userVerified])
        let signature = try sign(WebAuthn.signedData(authenticatorData: authData, clientDataJSON: clientData))
        return [
            "id": Base64URL.encode(record.id),
            "clientDataJSON": Base64URL.encode(clientData),
            "authenticatorData": Base64URL.encode(authData),
            "signature": Base64URL.encode(signature),
            "userHandle": Base64URL.encode(record.userHandle),
        ]
    }
}
