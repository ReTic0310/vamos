import Foundation
import Testing
import WebKit
@testable import Vamos

struct DownloadManagerTests {
    @Test func ファイル名からパスの区切りと制御文字を除く() {
        #expect(DownloadManager.sanitize("report.pdf") == "report.pdf")
        #expect(DownloadManager.sanitize("../../etc/passwd") == "etcpasswd")
        #expect(DownloadManager.sanitize("a\u{0}b\nc.txt") == "abc.txt")
        #expect(DownloadManager.sanitize("  ") == "ダウンロード")
        #expect(DownloadManager.sanitize(".hidden") == "hidden")
        #expect(DownloadManager.sanitize("名前:付き/ファイル.zip") == "名前付きファイル.zip")
    }

    @Test func 同じ名前があれば連番を付ける() {
        let dir = URL(fileURLWithPath: "/tmp/x", isDirectory: true)
        let taken: Set<String> = ["a.zip", "a (2).zip", "README"]
        let exists: (URL) -> Bool = { taken.contains($0.lastPathComponent) }
        #expect(DownloadManager.uniqueURL(for: "b.zip", in: dir, exists: exists).lastPathComponent == "b.zip")
        #expect(DownloadManager.uniqueURL(for: "a.zip", in: dir, exists: exists).lastPathComponent == "a (3).zip")
        #expect(DownloadManager.uniqueURL(for: "README", in: dir, exists: exists).lastPathComponent == "README (2)")
    }
}

/// 保存先と後始末（9.11）。保存先は一時フォルダで、「ダウンロード」フォルダには触れない
@MainActor
struct DownloadFlowTests {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "VamosDownload-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// 2 つが同時に始まると、どちらもまだファイルがないので、同じ保存先になっていた
    @Test func 同時に始まった同じ名前のダウンロードは別の保存先になる() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let manager = DownloadManager(directory: dir)
        let a = manager.reserveDestination(for: "report.pdf")
        let b = manager.reserveDestination(for: "report.pdf")
        #expect(a.lastPathComponent == "report.pdf")
        #expect(b.lastPathComponent == "report (2).pdf")
    }

    /// WebKit で本当にダウンロードする（ネットワークは使わず data: URL から）
    @Test func 同時の2つは別のファイルに保存され_隔離の属性が付く() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        // 利用者がすでに持っている同じ名前のファイル
        let existing = dir.appending(path: "Unknown.txt")
        try Data("利用者のファイル".utf8).write(to: existing)
        let webView = Self.webView()
        let manager = DownloadManager(directory: dir)
        await Self.start("one", in: webView) { manager.add($0) }
        await Self.start("two", in: webView) { manager.add($0) }
        #expect(await waitUntil { manager.items.allSatisfy { $0.status == .finished } }, "\(manager.items.map { "\($0.status) \($0.filename)" })")

        let destinations = manager.items.compactMap(\.destination)
        #expect(Set(destinations.map(\.lastPathComponent)) == ["Unknown (2).txt", "Unknown (3).txt"])
        let contents = try Set(destinations.map { try String(contentsOf: $0, encoding: .utf8) })
        #expect(contents == ["one", "two"])
        #expect(try String(contentsOf: existing, encoding: .utf8) == "利用者のファイル")
        for url in destinations {
            #expect((try? url.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties) != nil, "\(url.lastPathComponent)")
        }
    }

    /// 中止で消すのは、途中まで書いた自分のファイルだけ。同じ名前の既存のファイルは消さない
    @Test func 中止は途中のファイルだけを消し_名前を空ける() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let existing = dir.appending(path: "Unknown.txt")
        try Data("利用者のファイル".utf8).write(to: existing)
        let manager = DownloadManager(directory: dir)
        // 進行中の WKDownload は作れないので、保存先を決めずに止めたものを進行中として載せる
        let webView = Self.webView()
        let refuse = RefuseDestination()
        var started: WKDownload?
        await Self.start("x", in: webView) { download in
            download.delegate = refuse
            started = download
        }
        let download = try #require(started)
        #expect(await waitUntil { refuse.asked })
        manager.add(download)
        let item = try #require(manager.items.first)
        let partial = manager.reserveDestination(for: "Unknown.txt")
        #expect(partial.lastPathComponent == "Unknown (2).txt")
        item.destination = partial
        try Data("途中".utf8).write(to: partial)

        manager.cancel(item.id)
        #expect(item.status == .cancelled)
        #expect(!FileManager.default.fileExists(atPath: partial.path))
        #expect(try String(contentsOf: existing, encoding: .utf8) == "利用者のファイル")
        // 中止したら、同じ名前の番号を次のダウンロードで使える
        #expect(manager.reserveDestination(for: "Unknown.txt").lastPathComponent == "Unknown (2).txt")
    }

    private static func webView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        return WKWebView(frame: .zero, configuration: configuration)
    }

    /// WebKit の提案するファイル名は Unknown.txt。中身は `body`。
    /// 受け手は WebKit から渡されたその場で付ける（async 版で戻ってから付けると、間に合わずに中止になることがある）
    private static func start(_ body: String, in webView: WKWebView, attach: @escaping @MainActor (WKDownload) -> Void) async {
        let request = URLRequest(url: URL(string: "data:text/plain;charset=utf-8,\(body)")!)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            webView.startDownload(using: request) { download in
                MainActor.assumeIsolated { attach(download) }
                continuation.resume()
            }
        }
    }
}

/// 保存先を断る（ダウンロードは始まらずに終わる）
@MainActor
final class RefuseDestination: NSObject, WKDownloadDelegate {
    private(set) var asked = false

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        asked = true
        return nil
    }
}
