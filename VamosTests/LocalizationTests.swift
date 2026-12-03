import Foundation
import Testing
@testable import Vamos

/// 表示の言語（日本語と英語、要件定義書 10.6）。
/// 英語で通すときは `xcodebuild test -testLanguage en -only-testing:VamosTests/LocalizationTests`
@MainActor
struct LocalizationTests {
    // MARK: 部品

    private static let resources = Bundle.main.resourceURL!

    /// 言語ごとに組み込んだ文字列の表（en.lproj / ja.lproj）
    private static func bundle(_ language: String) throws -> Bundle {
        try #require(Bundle(url: resources.appendingPathComponent("\(language).lproj")))
    }

    private static func table(_ language: String, _ name: String = "Localizable") throws -> [String: String] {
        let url = resources.appendingPathComponent("\(language).lproj/\(name).strings")
        let dict = try #require(NSDictionary(contentsOf: url) as? [String: String], "\(language).lproj/\(name).strings がない")
        return dict
    }

    private static func pluralKeys(_ language: String) -> Set<String> {
        let url = resources.appendingPathComponent("\(language).lproj/Localizable.stringsdict")
        return Set((NSDictionary(contentsOf: url) as? [String: Any] ?? [:]).keys)
    }

    private static func english(_ key: String) throws -> String {
        try bundle("en").localizedString(forKey: key, value: "\u{1}missing", table: nil)
    }

    private static let japanese = try! NSRegularExpression(pattern: "[\\u3040-\\u30FF\\u3400-\\u9FFF]")

    private static func hasJapanese(_ text: String) -> Bool {
        japanese.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// 書式の指定子（%@ %lld %1$@ など）を、引数の番号を外して数える
    private static func specifiers(_ text: String) -> [String: Int] {
        let regex = try! NSRegularExpression(pattern: "%(?:\\d+\\$)?(#@\\w+@|@|lld|ld|d|f|%)")
        var counts: [String: Int] = [:]
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            let token = (text as NSString).substring(with: match.range(at: 1))
            counts[token.hasPrefix("#@") ? "lld" : token, default: 0] += 1
        }
        return counts
    }

    // MARK: 表の完全さ（元の String Catalog を読む）

    private static let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    private struct Catalog: Decodable {
        struct Unit: Decodable { var state: String; var value: String }
        struct Localization: Decodable { var stringUnit: Unit? }
        struct Entry: Decodable {
            var extractionState: String?
            var shouldTranslate: Bool?
            var localizations: [String: Localization]?
        }
        var sourceLanguage: String
        var strings: [String: Entry]
    }

    private static func catalog(_ name: String) throws -> Catalog {
        let data = try Data(contentsOf: repository.appendingPathComponent("Vamos/\(name).xcstrings"))
        return try JSONDecoder().decode(Catalog.self, from: data)
    }

    /// すべての項目に英語の訳があり、もう使っていない項目（stale）が残っていない。原文は日本語
    @Test func 表に訳し漏れと古い項目がない() throws {
        let catalog = try Self.catalog("Localizable")
        #expect(catalog.sourceLanguage == "ja")
        let entries = catalog.strings.filter { $0.value.shouldTranslate != false }
        #expect(entries.count > 400)
        #expect(entries.filter { $0.value.extractionState == "stale" }.keys.sorted() == [])
        #expect(entries.filter { $0.value.localizations?["en"] == nil }.keys.sorted() == [])
        // 英語と原文のどちらも「訳した」になっている（en の stringUnit がない項目は複数形の置き換えで持つ）
        let unfinished = entries.filter { entry in
            entry.value.localizations?.values.contains { $0.stringUnit.map { $0.state != "translated" } ?? false } ?? false
        }
        #expect(unfinished.keys.sorted() == [])
    }

    /// 英語の訳に日本語が混ざっていない。書式の指定子の数と種類が原文と同じ
    @Test func 英語の訳は英語だけで書式が原文と合う() throws {
        let catalog = try Self.catalog("Localizable")
        var mixed: [String] = []
        var mismatched: [String] = []
        for (key, entry) in catalog.strings {
            guard let english = entry.localizations?["en"]?.stringUnit?.value else { continue }
            if Self.hasJapanese(english) { mixed.append(key) }
            let source = entry.localizations?["ja"]?.stringUnit?.value ?? key
            if Self.specifiers(source) != Self.specifiers(english) { mismatched.append(key) }
        }
        #expect(mixed.sorted() == [])
        #expect(mismatched.sorted() == [])
    }

    /// 組み込んだ英語の表が、元の表と同じだけの項目を持つ
    @Test func 組み込んだ英語の表がそろっている() throws {
        let catalog = try Self.catalog("Localizable")
        let built = Set(try Self.table("en").keys).union(Self.pluralKeys("en"))
        let expected = Set(catalog.strings.filter { $0.value.shouldTranslate != false }.keys)
        #expect(expected.subtracting(built).sorted() == [])
    }

    /// Info.plist の使用目的も両方の言語にある
    @Test func 使用目的の文が両方の言語にある() throws {
        let keys = ["NSCalendarsFullAccessUsageDescription", "NSCameraUsageDescription", "NSLocationUsageDescription",
                    "NSLocationWhenInUseUsageDescription", "NSMicrophoneUsageDescription"]
        let ja = try Self.table("ja", "InfoPlist")
        let en = try Self.table("en", "InfoPlist")
        for key in keys {
            #expect(Self.hasJapanese(try #require(ja[key])))
            #expect(!Self.hasJapanese(try #require(en[key])))
        }
    }

    /// Info.plist だけで対応言語が分かる（en.lproj があるだけでなく、CFBundleLocalizations にも載せる）
    @Test func 対応言語にjaとenを載せる() {
        let languages = Bundle.main.object(forInfoDictionaryKey: "CFBundleLocalizations") as? [String] ?? []
        #expect(Set(languages) == ["ja", "en"])
    }

    /// 言語を変えたら「今すぐ再起動」と「あとで」を出す。起動したときと同じに戻したら出さない
    @Test func 言語を変えたら再起動を勧める() throws {
        #expect(L10n.needsRelaunch(.en, atLaunch: .ja))
        #expect(L10n.needsRelaunch(.system, atLaunch: .en))
        #expect(!L10n.needsRelaunch(.ja, atLaunch: .ja))
        #expect(try Self.english("今すぐ再起動") == "Restart Now")
        #expect(try Self.english("あとで") == "Later")
        #expect(try Self.english("言語を切り替えるには再起動が必要です") == "Restart Vamos to Change the Language")
        #expect(!Self.hasJapanese(try Self.english("開いているタブは元に戻りますが、プライベートウィンドウは閉じて元に戻りません。")))
    }

    // MARK: 訳の中身

    @Test func 代表的な文が英語に訳されている() throws {
        #expect(try Self.english("新しいタブ") == "New Tab")
        #expect(try Self.english("設定…") == "Settings…")
        #expect(try Self.english("検索するか URL を入力") == "Search or enter URL")
        #expect(try Self.english("download.untitled") == "download")
        #expect(try Self.english("settings.welcome.show") == "Show")
        // 語順の入れ替え（引数の番号つき）
        #expect(try Self.english("%@ にパスキーでログインします。\nアカウント：%@") == "Sign in to %1$@ with a passkey.\nAccount: %2$@")
    }

    /// 英語の複数形（1 とそれ以外で変わる）
    @Test func 英語の複数形() throws {
        let en = try Self.bundle("en")
        func format(_ key: String, _ args: CVarArg...) -> String {
            String(format: en.localizedString(forKey: key, value: nil, table: nil), locale: Locale(identifier: "en"), arguments: args)
        }
        #expect(format("%lld 日前", 1) == "1 day ago")
        #expect(format("%lld 日前", 3) == "3 days ago")
        #expect(format("Space %lld 個、ピン留め %lld 件（フォルダ %lld 個）、お気に入り %lld 件", 1, 2, 1, 1) == "1 Space, 2 pinned items (1 folder), 1 favorite")
        #expect(format("Space %lld 個、ピン留め %lld 件（フォルダ %lld 個）、お気に入り %lld 件", 6, 1, 0, 32) == "6 Spaces, 1 pinned item (0 folders), 32 favorites")
        #expect(format("履歴 %lld 件", 1) == "1 history item")
        #expect(format("前に取り込んだ Space %lld 個は飛ばします。", 2) == "2 Spaces imported before will be skipped.")
        #expect(format("「%@」に %lld 件を読み込みました", "Work", 1) == "Imported 1 password into “Work”")
        #expect(format("「%@」に %lld 件を読み込みました", "Work", 5) == "Imported 5 passwords into “Work”")
    }

    /// 日本語の表は原文のまま（日本語には複数形がない）
    @Test func 日本語は原文のまま() throws {
        let ja = try Self.bundle("ja")
        #expect(ja.localizedString(forKey: "新しいタブ", value: nil, table: nil) == "新しいタブ")
        #expect(ja.localizedString(forKey: "download.untitled", value: nil, table: nil) == "ダウンロード")
        let days = String(format: ja.localizedString(forKey: "%lld 日前", value: nil, table: nil), locale: Locale(identifier: "ja"), 3)
        #expect(days == "3 日前")
    }

    // MARK: 画面の言語（いま走っている言語で、どちらかになる）

    @Test func 画面の言語は日本語か英語() {
        #expect(L10n.supported.contains(L10n.language))
        #expect(L10n.locale.identifier == L10n.language)
    }

    /// 画面の言語どおりに出る（`-testLanguage en` なら英語、それ以外は日本語）
    @Test func いまの言語で引ける() {
        let tab = String(localized: "新しいタブ")
        #expect(tab == (L10n.language == "en" ? "New Tab" : "新しいタブ"))
        let list = L10n.list(["A", "B", "C"])
        #expect(list == (L10n.language == "en" ? "A, B, and C" : "A、B、C"))
    }

    @Test func はじめの案内に差し込み残りがない() {
        let html = WelcomeView.localizedHTML
        #expect(!html.contains("{{"))
        #expect(html.contains("lang=\"\(L10n.language)\""))
        if L10n.language == "en" {
            // CSS と JS のコメントは画面に出ないので除いて調べる
            let comments = try! NSRegularExpression(pattern: "(?m)/\\*[\\s\\S]*?\\*/|(?:^|\\s)//[^\\n]*")
            let visible = comments.stringByReplacingMatches(in: html, range: NSRange(html.startIndex..., in: html), withTemplate: "")
            #expect(!Self.hasJapanese(visible))
        }
        // 差し込む値は HTML として逃がす
        #expect(WelcomeView.strings.values.allSatisfy { !$0.isEmpty })
    }

    /// 翻訳の訳す先は画面の言語
    @Test func 翻訳の訳す先は画面の言語() {
        #expect(PageTranslator.target.minimalIdentifier == L10n.language)
    }

    // MARK: 書式（日付・数・大きさ）を両方の言語で

    @Test(arguments: ["ja", "en"]) func 書式は言語に合わせる(language: String) {
        let locale = Locale(identifier: language)
        let list = ListFormatter()
        list.locale = locale
        #expect(list.string(from: ["A", "B"]) == (language == "en" ? "A and B" : "A、B"))
        let size = ByteCountFormatter.string(fromByteCount: 1_500_000, countStyle: .file)
        #expect(!size.isEmpty)
        let number = 1234567.formatted(.number.locale(locale))
        #expect(number == "1,234,567")
        var style = Date.FormatStyle.dateTime.year().month().day().locale(locale)
        style.timeZone = TimeZone(identifier: "UTC")!
        let date = Date(timeIntervalSince1970: 0).formatted(style)
        #expect(date.contains("1970"))
        #expect(Self.hasJapanese(date) == (language == "ja"))
    }

    // MARK: 言語の選び方（設定の「言語」）

    @Test func 言語の選び方を保存して読み戻す() throws {
        let domain = "vamos.tests.l10n.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        #expect(L10n.choice(in: defaults, domain: domain) == .system)
        L10n.setChoice(.en, in: defaults)
        #expect(L10n.choice(in: defaults, domain: domain) == .en)
        // 起動の引数（-AppleLanguages）より下の、このアプリの領域に書く
        #expect(defaults.persistentDomain(forName: domain)?["AppleLanguages"] as? [String] == ["en"])
        L10n.setChoice(.ja, in: defaults)
        #expect(L10n.choice(in: defaults, domain: domain) == .ja)
        L10n.setChoice(.system, in: defaults)
        #expect(L10n.choice(in: defaults, domain: domain) == .system)
    }

    // MARK: ソースに訳されない日本語が残っていない

    /// 画面に出る日本語は、すべて `String(localized:)` か SwiftUI の文字列キーを通す。
    /// 例外：コメント、ログ、Arc から取り込むときの検索の別名、ルーティングの語彙（画面に出ない）、保存する印
    @Test func ソースに訳されない日本語が残っていない() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Vamos")
        let skipFiles: Set<String> = ["RoutingFeatures.swift", "RoutingContent.swift"]
        let skipLine = ["logger.", "Logger(", "debugDescription", "unknownOrigin =", "aliases:"]
        let localizedBefore = try NSRegularExpression(pattern: "(?:(?<![A-Za-z])(?:Text|Button|Picker|Toggle|TextField|Label|\\.help|Section|SecureField|Menu|LabeledContent)\\(|String\\(localized:|defaultValue:|comment:|verbatim:|prompt: Text\\()\\s*$")
        let enumerator = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var files = 0
        var found: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" && !skipFiles.contains(url.lastPathComponent) {
            files += 1
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n")
            for (number, line) in lines.enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") || skipLine.contains(where: line.contains) { continue }
                for range in Self.literals(line) {
                    let literal = String(line[range])
                    guard Self.hasJapanese(literal) else { continue }
                    let before = String(line[..<range.lowerBound])
                    if localizedBefore.firstMatch(in: before, range: NSRange(before.startIndex..., in: before)) != nil { continue }
                    found.append("\(url.lastPathComponent):\(number + 1): \(trimmed)")
                }
            }
        }
        #expect(files > 50)
        #expect(found == [])
    }

    /// 1 行の中の文字列リテラル（`"…"`）の範囲。`\( … )` の中の入れ子の文字列は、外側のリテラルの一部として扱う。`//` から先は見ない
    nonisolated static func literals(_ line: String) -> [Range<String.Index>] {
        let chars = Array(line)
        var result: [Range<String.Index>] = []
        func index(_ i: Int) -> String.Index { line.index(line.startIndex, offsetBy: i) }
        var i = 0
        while i < chars.count {
            if chars[i] == "/", i + 1 < chars.count, chars[i + 1] == "/" { break }
            guard chars[i] == "\"" else { i += 1; continue }
            var j = i + 1
            while j < chars.count {
                if chars[j] == "\\", j + 1 < chars.count, chars[j + 1] == "(" {
                    var k = j + 2
                    var depth = 1
                    while k < chars.count, depth > 0 {
                        if chars[k] == "(" { depth += 1 } else if chars[k] == ")" { depth -= 1 } else if chars[k] == "\"" {
                            var m = k + 1
                            while m < chars.count, chars[m] != "\"" { m += chars[m] == "\\" ? 2 : 1 }
                            k = m
                        }
                        k += 1
                    }
                    j = k
                    continue
                }
                if chars[j] == "\\" { j += 2; continue }
                if chars[j] == "\"" { break }
                j += 1
            }
            let end = min(j + 1, chars.count)
            result.append(index(i)..<index(end))
            i = end
        }
        return result
    }

    @Test func リテラルの切り出し() {
        let line = #"let a = String(localized: "x\("y")z") + "日本" // "コメント""#
        let parts = Self.literals(line).map { String(line[$0]) }
        #expect(parts == [#""x\("y")z""#, #""日本""#])
    }
}
