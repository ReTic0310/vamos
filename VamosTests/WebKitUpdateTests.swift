import Foundation
import Testing
@testable import Vamos

/// Web エンジンの更新の見張り（11.2）
@MainActor
struct WebKitUpdateTests {
    @Test func 版が変わったときだけ_1回だけ再起動を勧める() {
        var disk: String? = "21623.2.7"
        let watcher = WebKitUpdateWatcher(loadedVersion: "21623.2.7", readDiskVersion: { disk })
        var asked: [String] = []
        watcher.onUpdate = { asked.append($0) }

        watcher.check()
        #expect(asked.isEmpty) // 同じ版なら聞かない

        disk = "21623.3.1"
        watcher.check()
        watcher.check()
        #expect(asked == ["21623.3.1"]) // 同じ更新では 1 回だけ

        disk = "21623.4.0"
        watcher.check()
        #expect(asked == ["21623.3.1", "21623.4.0"]) // さらに更新が入れば、もう一度聞く
    }

    @Test func 版が読めなければ勧めない() {
        #expect(!WebKitUpdateWatcher.needsRestart(loaded: nil, onDisk: "1", notified: nil))
        #expect(!WebKitUpdateWatcher.needsRestart(loaded: "1", onDisk: nil, notified: nil))
        #expect(!WebKitUpdateWatcher.needsRestart(loaded: "1", onDisk: "", notified: nil))
    }

    @Test func この_Mac_の_WebKit_の版を読める() {
        // 読めないと、更新を見逃す。読み込んだ版とディスクの版は、更新の直後でなければ同じ
        let watcher = WebKitUpdateWatcher()
        #expect(watcher.loadedVersion?.isEmpty == false)
        #expect(WebKitUpdateWatcher.diskVersion() == watcher.loadedVersion)
    }
}
