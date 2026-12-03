import AppKit
import WebKit

/// Web エンジン（WebKit）の更新を見張る（11.2）。
/// Vamos は macOS の WebKit を使うので、エンジンのセキュリティ修正は macOS のアップデートと
/// バックグラウンドのセキュリティ対応で自動で入る。ただし起動中のアプリは、起動したときの WebKit を
/// 読み込んだままなので、修正が効くのは次の起動から。ディスクの版が変わったら再起動を勧める
@MainActor
final class WebKitUpdateWatcher {
    /// 起動したときに読み込んだ版
    let loadedVersion: String?
    /// ディスクの版を読む（テストで差し替える）
    private let readDiskVersion: () -> String?
    /// 知らせた版（同じ更新で何度も聞かない）
    private var notifiedVersion: String?
    private var timer: Timer?
    /// 更新が入った（引数はディスクの版）
    var onUpdate: ((String) -> Void)?

    /// /System/Library/Frameworks/WebKit.framework は、セキュリティ対応で差し替わる OS の領域を指している
    nonisolated static let frameworkInfo = URL(fileURLWithPath: "/System/Library/Frameworks/WebKit.framework/Resources/Info.plist")

    init(loadedVersion: String? = Bundle(for: WKWebView.self).object(forInfoDictionaryKey: "CFBundleVersion") as? String,
         readDiskVersion: @escaping () -> String? = WebKitUpdateWatcher.diskVersion) {
        self.loadedVersion = loadedVersion
        self.readDiskVersion = readDiskVersion
    }

    nonisolated static func diskVersion() -> String? {
        NSDictionary(contentsOf: frameworkInfo)?["CFBundleVersion"] as? String
    }

    /// 再起動を勧めるか。どちらかの版が読めないときは勧めない（誤って何度も聞かない）
    nonisolated static func needsRestart(loaded: String?, onDisk: String?, notified: String?) -> Bool {
        guard let loaded, let onDisk, !loaded.isEmpty, !onDisk.isEmpty else { return false }
        return loaded != onDisk && notified != onDisk
    }

    /// 今すぐ確かめる（スリープからの復帰、アプリに戻ったとき、1 時間ごと）
    func check() {
        let onDisk = readDiskVersion()
        guard Self.needsRestart(loaded: loadedVersion, onDisk: onDisk, notified: notifiedVersion), let onDisk else { return }
        notifiedVersion = onDisk
        onUpdate?(onDisk)
    }

    /// 見張りを始める。1 時間ごとの確認は、ほかの処理とまとめて動けるよう余裕を持たせる（CPU を起こさない）
    func start(center: NotificationCenter = NSWorkspace.shared.notificationCenter) {
        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        let timer = Timer(timeInterval: 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        timer.tolerance = 600
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        check()
    }
}
