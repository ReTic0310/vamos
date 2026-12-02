import AppKit

/// ただ 1 つのウィンドウ（10.1）。左のサイドバーと右の Web 表示で構成する。
/// タイトルバーは隠し、信号機のボタンはサイドバーの左上に来る。
@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate {
    private let browser: Browser
    private let sidebar = NSView()
    private let webContainer = WebContainerView()

    init(browser: Browser) {
        self.browser = browser
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.minSize = NSSize(width: 640, height: 400)
        window.center()
        window.setFrameAutosaveName("MainWindow")
        super.init(window: window)
        window.delegate = self
        buildContent()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func buildContent() {
        guard let window else { return }
        let root = NSView()
        root.wantsLayer = true
        // 色はサイドバーの背景の色味と、Web 表示の周りの余白にだけ使う（9.2）
        root.layer?.backgroundColor = NSColor(hex: browser.activeSpace.color)?.cgColor

        sidebar.translatesAutoresizingMaskIntoConstraints = false
        webContainer.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(sidebar)
        root.addSubview(webContainer)

        let margin: CGFloat = 8
        NSLayoutConstraint.activate([
            sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebar.topAnchor.constraint(equalTo: root.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: browser.state.settings.sidebarWidth),

            webContainer.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            webContainer.topAnchor.constraint(equalTo: root.topAnchor, constant: margin),
            webContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -margin),
            webContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -margin),
        ])
        window.contentView = root
    }

    // MARK: - NSWindowDelegate

    /// 赤いボタンはウィンドウを隠すだけで、アプリは終了しない（10.1）
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
    }
}
