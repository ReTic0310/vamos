import AppKit
import SwiftUI

/// 小さな別ウィンドウ 1 つ。上にアイコンつきのタブを並べて切り替える（10.4）
@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    let model: SettingsModel

    init(model: SettingsModel) {
        self.model = model
        let tabs = NSTabViewController()
        tabs.tabStyle = .toolbar
        tabs.canPropagateSelectedChildViewControllerTitle = false
        for (title, symbol, view) in [
            ("一般", "gearshape", AnyView(GeneralSettingsView(model: model))),
            ("プロファイル", "person.2", AnyView(ProfileSettingsView(model: model))),
            ("ショートカット", "command", AnyView(ShortcutSettingsView(shortcuts: SettingsModel.shortcuts()))),
            ("詳細", "slider.horizontal.3", AnyView(AdvancedSettingsView(model: model))),
        ] {
            let host = NSHostingController(rootView: view.frame(width: 520).frame(minHeight: 200, maxHeight: 560))
            host.sizingOptions = .preferredContentSize
            let item = NSTabViewItem(viewController: host)
            item.label = title
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            tabs.addTabViewItem(item)
        }
        let window = NSWindow(contentViewController: tabs)
        window.title = "設定"
        window.styleMask = [.titled, .closable]
        window.toolbarStyle = .preference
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
