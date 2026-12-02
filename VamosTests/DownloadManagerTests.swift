import Foundation
import Testing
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
