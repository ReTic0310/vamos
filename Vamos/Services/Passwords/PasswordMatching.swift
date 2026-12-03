import Foundation

/// パスワードを結び付けるオリジン（スキーム・ホスト・ポート。9.7）。ホストは小文字、既定のポートは省く
struct PasswordOrigin: Hashable, Sendable, CustomStringConvertible {
    var scheme: String
    var host: String
    /// 既定のポート（http の 80、https の 443）は nil
    var port: Int?

    init?(scheme: String, host: String, port: Int?) {
        let scheme = scheme.lowercased()
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        // 保存は https（と localhost）、取り込みは http・https に限る。ここではホストのあるスキームならよい（about:・data: などはホストがない）
        guard let first = scheme.first, first.isLetter, scheme.allSatisfy({ $0.isLetter || $0.isNumber || "+-.".contains($0) }),
              !host.isEmpty else { return nil }
        self.scheme = scheme
        self.host = host
        let standard = scheme == "https" ? 443 : scheme == "http" ? 80 : nil
        self.port = (port == nil || port == 0 || port == standard) ? nil : port
    }

    init?(url: URL) {
        guard let scheme = url.scheme, let host = url.host(percentEncoded: true) else { return nil }
        self.init(scheme: scheme, host: host, port: url.port)
    }

    /// `https://example.com` や `http://localhost:3000` の形の文字列から
    init?(_ text: String) {
        guard let url = URL(string: text) else { return nil }
        self.init(url: url)
    }

    var description: String {
        let shownHost = host.contains(":") ? "[\(host)]" : host
        return "\(scheme)://\(shownHost)\(port.map { ":\($0)" } ?? "")"
    }

    var isWeb: Bool { scheme == "http" || scheme == "https" }

    var isLocalhost: Bool {
        host == "localhost" || host.hasSuffix(".localhost") || host == "127.0.0.1" || host == "::1"
    }

    /// 保存を尋ねてよいか：https か、http の localhost だけ（9.7）
    var isSecureForSaving: Bool {
        scheme == "https" || (scheme == "http" && isLocalhost)
    }

    /// 同じサイトかを決める鍵：登録可能なドメイン。ないもの（IP アドレス・localhost など）はホストそのもの
    func site(_ list: PublicSuffixList = .shared) -> String {
        list.registrableDomain(of: host) ?? host
    }
}

/// 保存したパスワードと、入力先のオリジンの突き合わせ（9.7）。
/// 完全に同じオリジンを先に、次に同じサイト（スキームとポートが同じで、登録可能なドメインが同じ）。それ以外は使わない
enum PasswordMatching {
    enum Rank: Int, Comparable, Sendable {
        case exact = 0
        case sameSite = 1
        static func < (a: Rank, b: Rank) -> Bool { a.rawValue < b.rawValue }
    }

    /// `entry` を `target` に入れてよいか。nil なら使えない
    static func rank(entry: PasswordOrigin, target: PasswordOrigin, list: PublicSuffixList = .shared) -> Rank? {
        if entry == target { return .exact }
        guard entry.scheme == target.scheme, entry.port == target.port,
              let a = list.registrableDomain(of: entry.host), let b = list.registrableDomain(of: target.host), a == b else { return nil }
        return .sameSite
    }

    /// 候補を並べる：完全一致 → 同じサイト。同じ順位なら最近使った（なければ作った）順
    static func candidates(_ entries: [PasswordEntry], for target: PasswordOrigin, list: PublicSuffixList = .shared) -> [PasswordEntry] {
        entries.compactMap { entry -> (PasswordEntry, Rank)? in
            guard let origin = PasswordOrigin(entry.origin), let rank = rank(entry: origin, target: target, list: list) else { return nil }
            return (entry, rank)
        }
        .sorted { a, b in
            if a.1 != b.1 { return a.1 < b.1 }
            return (a.0.lastUsedAt ?? a.0.createdAt) > (b.0.lastUsedAt ?? b.0.createdAt)
        }
        .map(\.0)
    }

    /// 埋め込みの枠で候補を出し・入れ・保存を尋ねてよいか：一番上の枠か、一番上のページと同じサイトの枠だけ
    static func frameAllowed(frame: PasswordOrigin, isMainFrame: Bool, main: PasswordOrigin?, list: PublicSuffixList = .shared) -> Bool {
        if isMainFrame { return true }
        guard let main else { return false }
        return frame.site(list) == main.site(list)
    }
}

/// フォームの送信のあとに、保存を尋ねるか（9.7）。画面から切り離して試せるようにする
enum PasswordSaveDecision: Equatable, Sendable {
    /// 尋ねない
    case none
    /// 新しいサイト（またはアカウント）として保存を尋ねる
    case save
    /// 同じユーザー名の別のパスワード。更新を尋ねる
    case update(UUID)

    /// - Parameters:
    ///   - frame: 送信した枠のオリジン（WebKit の枠の情報から得たもの。ページが送った値は使わない）
    ///   - main: 一番上のページのオリジン
    ///   - existing: 同じプロファイルで、`frame` と完全に同じオリジンの保存済みのもの
    ///   - sameAsStored: 保存済みのパスワードと同じか（復号せずにハッシュで比べる。分からなければ nil）
    ///   - neverSave: 「このサイトでは保存しない」に入っている
    static func decide(frame: PasswordOrigin, isMainFrame: Bool, main: PasswordOrigin?, username: String, password: String,
                       existing: [PasswordEntry], neverSave: Bool, list: PublicSuffixList = .shared,
                       sameAsStored same: (PasswordEntry, String) -> Bool?) -> PasswordSaveDecision {
        guard !password.isEmpty, frame.isSecureForSaving, !neverSave,
              PasswordMatching.frameAllowed(frame: frame, isMainFrame: isMainFrame, main: main, list: list) else { return .none }
        if let known = existing.first(where: { $0.username == username }) {
            return same(known, password) == true ? .none : .update(known.id)
        }
        // ユーザー名のない送信（パスワードだけの再確認など）で、同じパスワードがすでにあれば尋ねない
        if username.isEmpty, existing.contains(where: { same($0, password) == true }) { return .none }
        return .save
    }
}

extension PasswordSaveDecision {
    /// 平文で比べる版（テスト用）
    static func decide(frame: PasswordOrigin, isMainFrame: Bool, main: PasswordOrigin?, username: String, password: String,
                       existing: [PasswordEntry], neverSave: Bool, list: PublicSuffixList = .shared,
                       storedPassword stored: (PasswordEntry) -> String?) -> PasswordSaveDecision {
        decide(frame: frame, isMainFrame: isMainFrame, main: main, username: username, password: password, existing: existing,
               neverSave: neverSave, list: list, sameAsStored: { entry, given in stored(entry).map { $0 == given } })
    }
}
