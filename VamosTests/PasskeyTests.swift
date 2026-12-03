import CryptoKit
import Foundation
import LocalAuthentication
import Testing
@testable import Vamos

struct WebAuthnEncodingTests {
    private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    @Test func CBORの符号化() {
        #expect(hex(CBOR.int(0).encoded()) == "00")
        #expect(hex(CBOR.int(23).encoded()) == "17")
        #expect(hex(CBOR.int(24).encoded()) == "1818")
        #expect(hex(CBOR.int(1000).encoded()) == "1903e8")
        #expect(hex(CBOR.int(-1).encoded()) == "20")
        #expect(hex(CBOR.int(-7).encoded()) == "26")
        #expect(hex(CBOR.int(-100).encoded()) == "3863")
        #expect(hex(CBOR.text("fmt").encoded()) == "63666d74")
        #expect(hex(CBOR.map([]).encoded()) == "a0")
        #expect(hex(CBOR.bytes(Data([1, 2])).encoded()) == "420102")
        #expect(hex(CBOR.array([.int(1), .int(-1)]).encoded()) == "820120")
    }

    @Test func base64urlはパディングなしで往復する() {
        let data = Data([0xfb, 0xff, 0xfe, 0x01])
        #expect(Base64URL.encode(data) == "-__-AQ")
        #expect(Base64URL.decode("-__-AQ") == data)
        #expect(Base64URL.decode("@@") == nil)
    }

    @Test func authenticatorDataの並び() {
        let key = P256.Signing.PrivateKey().publicKey
        let id = Data(repeating: 7, count: 16)
        let plain = WebAuthn.authenticatorData(rpID: "example.com", flags: [.userPresent, .userVerified])
        #expect(plain.count == 37)
        #expect(plain.prefix(32) == Data(SHA256.hash(data: Data("example.com".utf8))))
        #expect(plain[32] == 0x05)
        #expect(plain.suffix(4) == Data([0, 0, 0, 0]))

        let full = WebAuthn.authenticatorData(rpID: "example.com", flags: [.userPresent, .userVerified], credentialID: id, publicKey: key)
        #expect(full[32] == 0x45)
        #expect(full.subdata(in: 37..<53) == Data(count: 16))          // AAGUID
        #expect(full.subdata(in: 53..<55) == Data([0, 16]))            // 資格情報 ID の長さ
        #expect(full.subdata(in: 55..<71) == id)
        let cose = full.subdata(in: 71..<full.count)
        #expect(cose.count == 77)
        #expect(hex(cose.prefix(7)) == "a5010203262001")               // {1:2, 3:-7, -1:1, ...
        #expect(cose.subdata(in: 10..<42) == key.x963Representation.subdata(in: 1..<33))
    }

    @Test func 証明オブジェクトはnone() {
        let object = WebAuthn.attestationObject(authenticatorData: Data([1, 2, 3]))
        #expect(hex(object) == "a363666d74646e6f6e656761747453746d74a06861757468446174614301" + "0203")
    }

    @Test func clientDataJSONはオリジンとチャレンジを持つ() {
        let json = WebAuthn.clientDataJSON(type: "webauthn.get", challenge: Data([1, 2, 3]), origin: "https://example.com")
        #expect(String(decoding: json, as: UTF8.self) == #"{"type":"webauthn.get","challenge":"AQID","origin":"https://example.com","crossOrigin":false}"#)
    }

    @Test func rpIDの検証() {
        #expect(WebAuthn.isValid(rpID: "example.com", forHost: "example.com"))
        #expect(WebAuthn.isValid(rpID: "example.com", forHost: "login.example.com"))
        #expect(WebAuthn.isValid(rpID: "example.co.jp", forHost: "www.example.co.jp"))
        #expect(!WebAuthn.isValid(rpID: "co.jp", forHost: "example.co.jp"))
        #expect(!WebAuthn.isValid(rpID: "com", forHost: "example.com"))
        #expect(!WebAuthn.isValid(rpID: "evil.com", forHost: "example.com"))
        #expect(!WebAuthn.isValid(rpID: "ample.com", forHost: "example.com"))
        #expect(!WebAuthn.isValid(rpID: "login.example.com", forHost: "example.com"))
        #expect(WebAuthn.isValid(rpID: "localhost", forHost: "localhost"))
        #expect(!WebAuthn.isValid(rpID: "127.0.0.1", forHost: "127.0.0.1"))
        #expect(!WebAuthn.isValid(rpID: "", forHost: "example.com"))
    }

    @Test func オリジンはhttpsとlocalhostだけ() {
        #expect(WebAuthn.origin(scheme: "https", host: "example.com", port: 0) == "https://example.com")
        #expect(WebAuthn.origin(scheme: "https", host: "example.com", port: 443) == "https://example.com")
        #expect(WebAuthn.origin(scheme: "https", host: "example.com", port: 8443) == "https://example.com:8443")
        #expect(WebAuthn.origin(scheme: "http", host: "example.com", port: 80) == nil)
        #expect(WebAuthn.origin(scheme: "http", host: "localhost", port: 3000) == "http://localhost:3000")
        #expect(WebAuthn.origin(scheme: "file", host: "", port: 0) == nil)
    }
}

struct PasskeyCeremonyTests {
    private let challenge = Data(repeating: 9, count: 32)

    private func createRequest(rpID: String? = nil, algorithms: [Int] = [-7, -257], exclude: [Data] = []) -> PasskeyRequest {
        var publicKey: [String: Any] = [
            "challenge": Base64URL.encode(challenge),
            "user": ["id": Base64URL.encode(Data([1, 2, 3])), "name": "tao@example.com", "displayName": "Tao"],
            "pubKeyCredParams": algorithms.map { ["type": "public-key", "alg": $0] },
            "excludeCredentials": exclude.map { ["type": "public-key", "id": Base64URL.encode($0)] },
        ]
        if let rpID { publicKey["rp"] = ["id": rpID, "name": "Example"] }
        return PasskeyRequest(["type": "create", "publicKey": publicKey])!
    }

    private func record(_ id: Data, rpID: String = "example.com", key: P256.Signing.PrivateKey = .init()) -> PasskeyRecord {
        PasskeyRecord(id: id, profileID: UUID(), rpID: rpID, userHandle: Data([1, 2, 3]), userName: "tao", userDisplayName: "Tao",
                      createdAt: Date(), publicKey: key.publicKey.x963Representation, storage: .keychain)
    }

    /// 読めない passkeys.json を、次の登録で空の一覧に上書きしない（改名して残す）
    @MainActor @Test func 読めない記録は上書きせず改名して残す() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "VamosPasskeys-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "passkeys.json")
        let original = Data("[{\"未来の形式\": true}]".utf8)
        try original.write(to: file)

        let store = PasskeyStore(file: file)
        #expect(store.records.isEmpty)
        store.add(record(Data([9])))

        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        let broken = try #require(names.first { $0.hasPrefix("passkeys.broken-") })
        #expect(try Data(contentsOf: directory.appending(path: broken)) == original)
        #expect(PasskeyStore(file: file).records.count == 1)
    }

    @Test func 依頼を読む_壊れた依頼は読まない() {
        let request = createRequest(rpID: "example.com")
        #expect(request.kind == .create)
        #expect(request.rpID == "example.com")
        #expect(request.userID == Data([1, 2, 3]))
        #expect(request.algorithms == [-7, -257])
        #expect(PasskeyRequest(["type": "create"]) == nil)
        #expect(PasskeyRequest(["type": "other", "publicKey": ["challenge": "AQID"]]) == nil)
        #expect(PasskeyRequest(["type": "get", "publicKey": ["challenge": ""]]) == nil)
        #expect(PasskeyRequest("not a dictionary") == nil)
    }

    @Test func 作成の検査() {
        #expect(PasskeyCeremony.validateCreate(createRequest(), host: "login.example.com", existing: []) == .success("login.example.com"))
        #expect(PasskeyCeremony.validateCreate(createRequest(rpID: "example.com"), host: "login.example.com", existing: []) == .success("example.com"))
        #expect(PasskeyCeremony.validateCreate(createRequest(rpID: "evil.com"), host: "example.com", existing: []) == .failure(.security))
        #expect(PasskeyCeremony.validateCreate(createRequest(algorithms: [-257]), host: "example.com", existing: []) == .failure(.notSupported))
        let mine = Data(repeating: 4, count: 16)
        #expect(PasskeyCeremony.validateCreate(createRequest(exclude: [mine]), host: "example.com", existing: [record(mine)]) == .failure(.invalidState))
        // 別のサイトの資格情報は除外の対象にならない
        #expect(PasskeyCeremony.validateCreate(createRequest(exclude: [mine]), host: "example.com", existing: [record(mine, rpID: "other.com")]) == .success("example.com"))
    }

    @Test func 認証の候補() {
        let a = record(Data(repeating: 1, count: 16))
        let b = record(Data(repeating: 2, count: 16))
        let other = record(Data(repeating: 3, count: 16), rpID: "other.com")
        let any = PasskeyRequest(["type": "get", "publicKey": ["challenge": "AQID", "rpId": "example.com"]])!
        guard case .success(let (rpID, found)) = PasskeyCeremony.candidates(any, host: "www.example.com", records: [a, b, other]) else { Issue.record(); return }
        #expect(rpID == "example.com")
        #expect(found.map(\.id) == [a.id, b.id])
        let allowB = PasskeyRequest(["type": "get", "publicKey": ["challenge": "AQID", "allowCredentials": [["type": "public-key", "id": Base64URL.encode(b.id)]]]])!
        guard case .success(let (_, onlyB)) = PasskeyCeremony.candidates(allowB, host: "example.com", records: [a, b]) else { Issue.record(); return }
        #expect(onlyB.map(\.id) == [b.id])
        #expect(PasskeyCeremony.candidates(any, host: "example.com", records: [other]).isFailure)
        let wrong = PasskeyRequest(["type": "get", "publicKey": ["challenge": "AQID", "rpId": "evil.com"]])!
        #expect(PasskeyCeremony.candidates(wrong, host: "example.com", records: [a]).failure == .security)
    }

    @Test func 認証の署名はサイトの公開鍵で検証できる() throws {
        let key = P256.Signing.PrivateKey()
        let rec = record(Data(repeating: 5, count: 16), key: key)
        let reply = try PasskeyCeremony.assertionReply(rpID: "example.com", origin: "https://example.com", challenge: challenge, record: rec) { data in
            try key.signature(for: data).derRepresentation
        }
        let authData = try #require(Base64URL.decode(reply["authenticatorData"] as! String))
        let clientData = try #require(Base64URL.decode(reply["clientDataJSON"] as! String))
        let signature = try P256.Signing.ECDSASignature(derRepresentation: try #require(Base64URL.decode(reply["signature"] as! String)))
        let publicKey = try P256.Signing.PublicKey(x963Representation: rec.publicKey)
        #expect(publicKey.isValidSignature(signature, for: authData + Data(SHA256.hash(data: clientData))))
        #expect(authData[32] == 0x05)
        #expect(reply["userHandle"] as? String == Base64URL.encode(Data([1, 2, 3])))
        let json = try JSONSerialization.jsonObject(with: clientData) as! [String: Any]
        #expect(json["type"] as? String == "webauthn.get")
        #expect(json["challenge"] as? String == Base64URL.encode(challenge))
    }

    @Test func 作成の応答は公開鍵と証明を持つ() throws {
        let key = P256.Signing.PrivateKey().publicKey
        let id = Data(repeating: 6, count: 16)
        let reply = PasskeyCeremony.registrationReply(rpID: "example.com", origin: "https://example.com", challenge: challenge, credentialID: id, publicKey: key)
        #expect(reply["id"] as? String == Base64URL.encode(id))
        #expect(reply["publicKeyAlgorithm"] as? Int == -7)
        let spki = try #require(Base64URL.decode(reply["publicKey"] as! String))
        #expect(try P256.Signing.PublicKey(derRepresentation: spki).x963Representation == key.x963Representation)
        let attestation = try #require(Base64URL.decode(reply["attestationObject"] as! String))
        let authData = try #require(Base64URL.decode(reply["authenticatorData"] as! String))
        #expect(attestation.suffix(authData.count) == authData)
    }

    @MainActor
    @Test func 記録はプロファイルごとに分かれ消せる() {
        // キーチェーンの鍵を消す呼び出しは、使い捨ての項目名に向ける（利用者の「Vamos Passkeys」に触れない）
        let store = PasskeyStore(file: nil, keychainService: TestKeychain.service("VamosTests-"))
        #expect(KeychainWipeGuard.allowsWipe(service: store.keychainService))
        var a = record(Data(repeating: 1, count: 16))
        let profile = a.profileID
        a.storage = .secureEnclave(Data([0]))
        store.add(a)
        store.add(record(Data(repeating: 2, count: 16)))
        #expect(store.records(profileID: profile).count == 1)
        #expect(store.records(profileID: profile, rpID: "example.com").count == 1)
        store.deleteAll(profileID: profile)
        #expect(store.records.count == 1)
        store.delete(Data(repeating: 2, count: 16))
        #expect(store.records.isEmpty)
    }
}

struct SecureEnclaveKeyTests {
    /// 保存した表現から鍵を戻して署名でき、記録した公開鍵で検証できる（利用者の確認を求めない鍵で試す）
    @MainActor @Test(.enabled(if: SecureEnclave.isAvailable)) func 保存した鍵を戻して署名できる() throws {
        var error: Unmanaged<CFError>?
        let access = try #require(SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage], &error))
        let key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access)
        let record = PasskeyRecord(id: Data([1]), profileID: UUID(), rpID: "example.com", userHandle: Data([1]), userName: "", userDisplayName: "",
                                   createdAt: Date(), publicKey: key.publicKey.x963Representation, storage: .secureEnclave(key.dataRepresentation))
        let data = Data("hello".utf8)
        let der = try PasskeyStore.sign(data, with: record, context: LAContext())
        let publicKey = try P256.Signing.PublicKey(x963Representation: record.publicKey)
        #expect(publicKey.isValidSignature(try P256.Signing.ECDSASignature(derRepresentation: der), for: data))
    }
}

extension Result {
    var isFailure: Bool { if case .failure = self { true } else { false } }
    var failure: Failure? { if case .failure(let f) = self { f } else { nil } }
}
