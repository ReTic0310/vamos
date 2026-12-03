import Foundation

/// 表示の言語（日本語と英語。要件定義書 10.6）。文字列は Localizable.xcstrings に置き、コードでは `String(localized:)` で引く
enum L10n {
    /// 対応する言語
    static let supported = ["ja", "en"]

    /// いま画面に使っている言語（"ja" か "en"）。システムの言語の順と、設定の「言語」で決まる。どちらでもなければ日本語
    static var language: String {
        let preferred = Bundle.main.preferredLocalizations.first ?? "ja"
        return supported.first { preferred.hasPrefix($0) } ?? "ja"
    }

    /// 画面の言語の Locale（並べ方や日付の書き方）
    static var locale: Locale { Locale(identifier: language) }

    /// 並べる（日本語は「A、B、C」、英語は「A, B, and C」）
    static func list(_ items: [String]) -> String {
        let formatter = ListFormatter()
        formatter.locale = locale
        return formatter.string(from: items) ?? items.joined(separator: ", ")
    }

    // MARK: 言語の選び方（設定の「言語」。次に起動したときから効く）

    enum Choice: String, CaseIterable, Identifiable, Sendable {
        case system, ja, en
        var id: String { rawValue }
    }

    private static let key = "AppleLanguages"

    /// このアプリだけに設定した言語。なければシステムに合わせる
    /// - Parameter domain: 読む設定の領域（ふだんはこのアプリ。テストでは別の領域）
    static func choice(in defaults: UserDefaults = .standard, domain: String? = Bundle.main.bundleIdentifier) -> Choice {
        guard let domain, let first = (defaults.persistentDomain(forName: domain)?[key] as? [String])?.first else { return .system }
        return Choice(rawValue: String(first.prefix(2))) ?? .system
    }

    static func setChoice(_ choice: Choice, in defaults: UserDefaults = .standard) {
        switch choice {
        case .system: defaults.removeObject(forKey: key)
        case .ja, .en: defaults.set([choice.rawValue], forKey: key)
        }
    }
}
