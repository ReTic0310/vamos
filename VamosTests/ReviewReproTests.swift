import AppKit
import Foundation
import Testing
@testable import Vamos

/// レビューで見つけた不具合の再現（直すまでは落ちる・止まる）
@MainActor
struct ReviewReproTests {
    /// コマンドバーの候補の太字：`row.title.lowercased()` で見つけた位置（小文字にした別の文字列の添字）を、
    /// 元の `row.title` に当てて数えている（CommandBarView.swift RowView.title）。
    /// トルコ語の İ は小文字にすると 2 つの Unicode スカラー（i + U+0307）になり、UTF-8 で 1 バイト長くなる。
    /// 大文字の İ が多い題名の後ろの語に一致すると、添字が元の文字列の外を指して落ちる
    @Test func 大文字のİが多い題名の候補を出しても落ちない() throws {
        let browser = Browser(state: .initial())
        // 検索候補を取りに行かない（通信しない）
        browser.windowView.updateSettings { $0.suggestions = false }
        let history = HistoryStore(file: nil)
        let title = "ŞİRKETİN İÇİNDEKİ GİZLİ BİLGİ - BBC"  // 同じ題名を ASCII の I にすると通る
        history.record(profileID: browser.activeSpace.profileID, url: URL(string: "https://www.bbc.com/turkce/articles/x")!, title: title, weight: 5)
        let favicons = FaviconStore(directory: FileManager.default.temporaryDirectory.appending(path: "VamosReview-\(UUID().uuidString)"), persistent: false)
        let bar = CommandBarView(browser: browser.windowView, favicons: favicons,
                                 history: history.all(profileID: browser.activeSpace.profileID), mode: .newTab)
        let field = try #require(Mirror(reflecting: bar).children.first { $0.label == "field" }?.value as? NSTextField)
        // 「bbc」と打った（入力の最初の語を、題名の中で太字にする）
        field.stringValue = "bbc"
        bar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        #expect(true)
    }
}

/// routing.json の保存は、メインスレッドで pruned → JSON にする → F_FULLFSYNC まで同期で行う（SpaceRouter.saveNow）。
/// 学ぶのはページを見終えるたび（ExternalLinkRouting.finishVisit）で、2 秒おきに保存が走る。
/// 特徴が上限（8000）まで溜まると、1 回の保存がメインを 1 フレーム（16ms）より長く止める
@MainActor
struct ReviewRoutingSaveTests {
    @Test func 学んだ特徴が上限まで溜まっても保存でメインを止めない() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "VamosReviewRouting-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let router = SpaceRouter(file: dir.appending(path: "routing.json"))
        let spaces = (0..<4).map { _ in UUID() }
        // ふつうに使って溜まる量：1 ページ 30 語ほど、400 ページ
        for page in 0..<400 {
            let features = (0..<30).map { RoutingFeatures.Feature(group: .title, key: "w\(page)-\($0)", value: 0.18) }
            let example = RoutingExample(features: features, salt: router.model.salt, spaces: spaces)
            router.learn(example, space: spaces[page % 4], weight: 1)
        }
        let clock = ContinuousClock()
        let elapsed = clock.measure { router.saveNow() }
        let size = (try? FileManager.default.attributesOfItem(atPath: dir.appending(path: "routing.json").path)[.size] as? Int) ?? 0
        print("REVIEW routing.json \(size) bytes, saveNow \(elapsed)")
        #expect(elapsed < .milliseconds(16), "saveNow がメインを \(elapsed) 止めた（routing.json \(size) バイト）")
    }
}
