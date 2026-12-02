import AppKit

/// Space の作成と編集の小窓（9.2）：名前、色（8 色の見本）、プロファイル
@MainActor
final class SpaceEditor: NSViewController {
    private let browser: Browser
    private let spaceID: UUID?
    private let name = NSTextField()
    private let profiles = NSPopUpButton()
    private var swatches: [NSButton] = []
    private var color: String
    var onDone: (() -> Void)?

    init(browser: Browser, spaceID: UUID?) {
        self.browser = browser
        self.spaceID = spaceID
        let space = spaceID.flatMap { browser.state.space($0) }
        color = space?.color ?? SpaceColor.swatches[browser.state.spaces.count % SpaceColor.swatches.count]
        super.init(nibName: nil, bundle: nil)
        name.stringValue = space?.name ?? ""
        name.placeholderString = "名前"
        for profile in browser.state.profiles {
            profiles.addItem(withTitle: profile.name)
            profiles.lastItem?.representedObject = profile.id
        }
        let profileID = space?.profileID ?? browser.activeSpace.profileID
        if let index = browser.state.profiles.firstIndex(where: { $0.id == profileID }) { profiles.selectItem(at: index) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let colors = NSStackView()
        colors.spacing = 6
        for hex in SpaceColor.swatches {
            let button = NSButton(title: "", target: self, action: #selector(pick(_:)))
            button.isBordered = false
            button.wantsLayer = true
            button.layer?.cornerRadius = 9
            button.layer?.backgroundColor = NSColor(hex: hex)?.cgColor
            button.identifier = NSUserInterfaceItemIdentifier(hex)
            button.widthAnchor.constraint(equalToConstant: 18).isActive = true
            button.heightAnchor.constraint(equalToConstant: 18).isActive = true
            swatches.append(button)
            colors.addArrangedSubview(button)
        }
        let done = NSButton(title: spaceID == nil ? "作成" : "保存", target: self, action: #selector(save))
        done.keyEquivalent = "\r"
        let profileRow = NSStackView(views: [NSTextField(labelWithString: "プロファイル"), profiles])
        profileRow.spacing = 8
        let stack = NSStackView(views: [name, colors, profileRow, done])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        name.widthAnchor.constraint(equalToConstant: 216).isActive = true
        view = stack
        updateSwatches()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(name)
    }

    @objc private func pick(_ sender: NSButton) {
        color = sender.identifier?.rawValue ?? color
        updateSwatches()
    }

    private func updateSwatches() {
        for button in swatches {
            let selected = button.identifier?.rawValue == color
            button.layer?.borderWidth = selected ? 2 : 0
            button.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.6).cgColor
        }
    }

    @objc private func save() {
        let title = name.stringValue.trimmingCharacters(in: .whitespaces)
        let profileID = profiles.selectedItem?.representedObject as? UUID ?? browser.state.profiles[0].id
        if let spaceID {
            browser.updateSpace(spaceID, name: title, color: color, profileID: profileID)
        } else {
            browser.createSpace(name: title.isEmpty ? "Space \(browser.state.spaces.count + 1)" : title, color: color, profileID: profileID)
        }
        onDone?()
    }
}
