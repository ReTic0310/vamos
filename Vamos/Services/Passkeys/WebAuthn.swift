import CryptoKit
import Foundation

/// WebAuthn の値の組み立て（9.6）。画面と鍵の置き場から切り離し、バイト列をテストできるようにする
enum WebAuthn {
    /// 認証器のフラグ
    struct Flags: OptionSet {
        let rawValue: UInt8
        /// 利用者の存在
        static let userPresent = Flags(rawValue: 0x01)
        /// 本人確認
        static let userVerified = Flags(rawValue: 0x04)
        /// 資格情報のデータを含む
        static let attestedCredentialData = Flags(rawValue: 0x40)
    }

    /// AAGUID はすべて 0（9.6）
    static let aaguid = Data(count: 16)
    /// ES256
    static let es256: Int = -7

    /// `rpIdHash(32) | flags(1) | signCount(4) | [attestedCredentialData]`
    static func authenticatorData(rpID: String, flags: Flags, signCount: UInt32 = 0,
                                  credentialID: Data? = nil, publicKey: P256.Signing.PublicKey? = nil) -> Data {
        var data = Data(SHA256.hash(data: Data(rpID.utf8)))
        var flags = flags
        if credentialID != nil, publicKey != nil { flags.insert(.attestedCredentialData) }
        data.append(flags.rawValue)
        data.append(contentsOf: withUnsafeBytes(of: signCount.bigEndian) { Array($0) })
        if let credentialID, let publicKey {
            data.append(aaguid)
            data.append(contentsOf: withUnsafeBytes(of: UInt16(credentialID.count).bigEndian) { Array($0) })
            data.append(credentialID)
            data.append(coseKey(publicKey))
        }
        return data
    }

    /// COSE_Key（EC2、P-256、ES256）
    static func coseKey(_ key: P256.Signing.PublicKey) -> Data {
        let point = key.x963Representation   // 0x04 | X(32) | Y(32)
        let x = point.subdata(in: 1..<33)
        let y = point.subdata(in: 33..<65)
        return CBOR.map([
            (.int(1), .int(2)),        // kty: EC2
            (.int(3), .int(es256)),    // alg: ES256
            (.int(-1), .int(1)),       // crv: P-256
            (.int(-2), .bytes(x)),
            (.int(-3), .bytes(y)),
        ]).encoded()
    }

    /// 証明は `fmt: "none"`（9.6）
    static func attestationObject(authenticatorData: Data) -> Data {
        CBOR.map([
            (.text("fmt"), .text("none")),
            (.text("attStmt"), .map([])),
            (.text("authData"), .bytes(authenticatorData)),
        ]).encoded()
    }

    /// `clientDataJSON` はアプリ側で組み立てる。`origin` はページの申告ではなく送り元の枠から得たもの（N-03）
    static func clientDataJSON(type: String, challenge: Data, origin: String) -> Data {
        let fields = [
            "\"type\":\(jsonString(type))",
            "\"challenge\":\(jsonString(Base64URL.encode(challenge)))",
            "\"origin\":\(jsonString(origin))",
            "\"crossOrigin\":false",
        ]
        return Data(("{" + fields.joined(separator: ",") + "}").utf8)
    }

    private static func jsonString(_ value: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [value], options: [.withoutEscapingSlashes])) ?? Data("[\"\"]".utf8)
        let text = String(decoding: data, as: UTF8.self)
        return String(text.dropFirst().dropLast())
    }

    /// 署名の対象：`authenticatorData || SHA-256(clientDataJSON)`
    static func signedData(authenticatorData: Data, clientDataJSON: Data) -> Data {
        authenticatorData + Data(SHA256.hash(data: clientDataJSON))
    }

    // MARK: rpID（N-03）

    /// `rpID` は、ページのホスト名と同じか、その親で、かつ公開サフィックスそのものではないこと
    static func isValid(rpID: String, forHost host: String, publicSuffix: (String) -> String? = { PublicSuffixList.shared.registrableDomain(of: $0) }) -> Bool {
        let rpID = rpID.lowercased()
        let host = host.lowercased()
        guard !rpID.isEmpty, host == rpID || host.hasSuffix("." + rpID) else { return false }
        if rpID == "localhost" { return true }
        // IP アドレスと、登録可能なドメインが取れないもの（= 公開サフィックスそのもの）は認めない
        if PublicSuffixList.isIPAddress(rpID) { return false }
        return publicSuffix(rpID) != nil
    }

    /// 送り元の枠から得たオリジン。一番上の枠の `https`（または `localhost`）だけを受け付ける（N-03）
    static func origin(scheme: String, host: String, port: Int) -> String? {
        let scheme = scheme.lowercased()
        let isLocal = host == "localhost" || host.hasSuffix(".localhost")
        guard scheme == "https" || (scheme == "http" && isLocal), !host.isEmpty else { return nil }
        let defaultPort = scheme == "https" ? 443 : 80
        return "\(scheme)://\(host)" + (port == 0 || port == defaultPort ? "" : ":\(port)")
    }
}

/// base64url（パディングなし）
enum Base64URL {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ text: String) -> Data? {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64.append("=") }
        return Data(base64Encoded: base64)
    }
}

/// 必要な分だけの CBOR の符号化（RFC 8949）。並びは渡した順のまま
indirect enum CBOR: Equatable {
    case unsigned(UInt64)
    /// 値は `-1 - n`
    case negative(UInt64)
    case bytes(Data)
    case text(String)
    case array([CBOR])
    case map([(CBOR, CBOR)])

    static func int(_ value: Int) -> CBOR {
        value >= 0 ? .unsigned(UInt64(value)) : .negative(UInt64(-1 - value))
    }

    static func == (lhs: CBOR, rhs: CBOR) -> Bool { lhs.encoded() == rhs.encoded() }

    func encoded() -> Data {
        var out = Data()
        encode(into: &out)
        return out
    }

    private func encode(into out: inout Data) {
        switch self {
        case .unsigned(let n): Self.head(0, n, &out)
        case .negative(let n): Self.head(1, n, &out)
        case .bytes(let data):
            Self.head(2, UInt64(data.count), &out)
            out.append(data)
        case .text(let string):
            let utf8 = Data(string.utf8)
            Self.head(3, UInt64(utf8.count), &out)
            out.append(utf8)
        case .array(let items):
            Self.head(4, UInt64(items.count), &out)
            for item in items { item.encode(into: &out) }
        case .map(let pairs):
            Self.head(5, UInt64(pairs.count), &out)
            for (key, value) in pairs {
                key.encode(into: &out)
                value.encode(into: &out)
            }
        }
    }

    private static func head(_ major: UInt8, _ value: UInt64, _ out: inout Data) {
        let m = major << 5
        switch value {
        case 0..<24: out.append(m | UInt8(value))
        case 24..<0x100: out.append(contentsOf: [m | 24, UInt8(value)])
        case 0x100..<0x10000: out.append(m | 25); out.append(contentsOf: withUnsafeBytes(of: UInt16(value).bigEndian) { Array($0) })
        case 0x10000..<0x1_0000_0000: out.append(m | 26); out.append(contentsOf: withUnsafeBytes(of: UInt32(value).bigEndian) { Array($0) })
        default: out.append(m | 27); out.append(contentsOf: withUnsafeBytes(of: value.bigEndian) { Array($0) })
        }
    }
}
