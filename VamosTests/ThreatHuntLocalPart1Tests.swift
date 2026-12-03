import AppKit
import Foundation
import Testing
import WebKit
@testable import Vamos

/// ローカル（ページの中身以外）の脅威の洗い出しのうち、検索候補へ送る文字とプライベートウィンドウのダウンロード。
/// 保存場所は一時フォルダ、キーチェーンは使い捨てのサービス名だけを使う
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)))
struct ThreatHuntLocalPart1Tests {
    let passwordService = TestKeychain.service("VamosTests ThreatHunt ")

    private func tempDirectory() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "VamosThreatHunt-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    // MARK: - 検索候補へ送る文字

    /// コマンドバー・URL バーに貼った（打った）URL は、検索候補の取得のために、そのまま検索エンジン（既定で Google）へ送られる。
    /// ワンタイムのログインのリンク・パスワードの再設定・OAuth のコード・社内の URL・リンクを知っていれば読める文書が、第三者に渡る。
    /// プライベートウィンドウでも同じ。Chrome は https のパス・クエリ・ユーザー名・ポートを含む入力を送らない
    @Test func 貼ったURLのトークンや社内のURLを検索候補の取得に送らない() {
        let inputs = [
            "https://app.example.com/magic-login?token=abc123",
            "https://accounts.example.com/reset-password?code=987654",
            "https://intranet.corp.example/hr/payroll/2026",
            "https://docs.google.com/document/d/1AbCdEfGhIjKlMnOpQrStUvWxYz/edit",
            "https://zoom.us/j/85512345678?pwd=SecretPass",
            "http://192.168.1.1:8080/admin?session=abc",
            "https://user:hunter2@example.com/",
        ]
        let sent = inputs.filter { CommandBarModel.suggestURL(for: $0, engine: .google) != nil }
        #expect(sent.isEmpty, "検索候補の取得で suggestqueries.google.com へ送る：\n\(sent.joined(separator: "\n"))")
    }

    // MARK: - プライベートウィンドウ

    /// プライベートウィンドウのダウンロードは、ふだんのウィンドウのダウンロードの一覧（同じ DownloadManager）に出る
    @Test func プライベートのダウンロードはふだんのウィンドウの一覧に出ない() async throws {
        let directory = tempDirectory()
        let downloads = directory.appending(path: "Downloads", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: directory)
            PasswordStore.removeAllKeychainItems(service: passwordService)
        }
        let browser = Browser(state: .initial())
        let main = TabRuntime(browser: browser, directory: directory, dataStores: .memory, passwordService: passwordService, downloadsDirectory: downloads)
        let privateSession = PrivateSession(main: main, iconDirectory: directory) { browser.state.profiles.first?.id }
        defer { privateSession.close() }
        let tab = privateSession.browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let view = try #require(privateSession.runtime.view(for: tab))
        _ = await waitUntil(timeout: .seconds(10)) { !view.webView.isLoading }
        let download = await view.webView.startDownload(using: URLRequest(url: URL(string: "data:text/plain;base64,aGVsbG8=")!))
        privateSession.runtime.downloads.add(download, isPrivate: true)
        privateSession.close()
        // ふだんのウィンドウのダウンロードの一覧（DownloadsView は main.downloads.items をそのまま出す）
        let shown = main.downloads.items.filter(\.isPrivate)
        #expect(shown.isEmpty, "プライベートウィンドウを閉じたあとも、ふだんのウィンドウの一覧に \(shown.map(\.filename)) が出る")
    }
}
