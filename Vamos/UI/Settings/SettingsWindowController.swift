import AppKit
import SwiftUI

/// 小さな別ウィンドウ 1 つ（10.4）。Roa と同じく、上にアイコンと名前のタブを並べて切り替える（タブは SwiftUI で描く）
@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    let model: SettingsModel

    init(model: SettingsModel) {
        self.model = model
        let host = NSHostingController(rootView: SettingsRootView(model: model))
        host.sizingOptions = .preferredContentSize
        let window = NSWindow(contentViewController: host)
        window.title = String(localized: "設定")
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        super.init(window: window)
        // ウィンドウの委任先はメニューの動作の受け手にもなる（⌘W）
        window.delegate = self
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// ⌘W は「タブを閉じる」に割り当てているので、設定ウィンドウではウィンドウを閉じる
    @objc func closeTab(_ sender: Any?) {
        window?.performClose(sender)
    }
}
