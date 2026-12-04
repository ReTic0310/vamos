import Testing
import Foundation
@testable import Vamos

/// Arc の置き場を選択画面なしで読む（読むだけの権限。要件定義書 N-09・F-06）。
/// テストのプロセスはサンドボックスの中でも Xcode が読み取りを広げており、Arc の外の `~/.zshrc` も権限なしで読めた（2026-12-04 実測）。
/// そのため、ここでは指す場所だけを確かめ、権限の効き目は実機の取り込みで確かめる。読めなければ今までどおり選択画面を出す
@MainActor
struct ArcAccessTests {
    @Test func Arcの置き場は本物のホームを指す() throws {
        let arc = try #require(AppDelegate.arcDirectory)
        #expect(arc.path(percentEncoded: false).hasSuffix("/Library/Application Support/Arc/"))
        #expect(!arc.path(percentEncoded: false).contains("/Containers/"), "コンテナの中を指している")
        #expect(AppDelegate.ArcSource(arc).sidebar.lastPathComponent == "StorableSidebar.json")
    }
}
