import AppKit
import SwiftUI

/// URL バーと一覧に出す拡張機能 1 つ分（拡張機能の設計書 3.2・9.1）
struct ExtensionItem: Identifiable, Equatable {
    let id: UUID
    let name: String
    let icon: NSImage?
    let badge: String
    let enabled: Bool
    let pinned: Bool
    /// 今のページで動いている（一覧の「このサイトで動いているもの」）
    let active: Bool
    let hasOptions: Bool
    let siteAccess: ExtensionRecord.SiteAccess

    static func == (a: ExtensionItem, b: ExtensionItem) -> Bool {
        a.id == b.id && a.name == b.name && a.icon === b.icon && a.badge == b.badge && a.enabled == b.enabled
            && a.pinned == b.pinned && a.active == b.active && a.hasOptions == b.hasOptions && a.siteAccess == b.siteAccess
    }
}

/// 固定した拡張機能のボタン（URL バー）。アイコンそのままの色で描き、右下にバッジ
@MainActor
final class ExtensionIconButton: HoverView {
    let itemID: UUID
    var onClick: ((ExtensionIconButton) -> Void)?
    var menuProvider: (() -> NSMenu?)?
    private var item: ExtensionItem

    init(_ item: ExtensionItem) {
        self.item = item
        itemID = item.id
        super.init(frame: NSRect(x: 0, y: 0, width: 24, height: 22))
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: 24), heightAnchor.constraint(equalToConstant: 22)])
        setAccessibilityRole(.button)
        update(item)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(_ item: ExtensionItem) {
        self.item = item
        toolTip = item.badge.isEmpty ? item.name : "\(item.name)（\(item.badge)）"
        setAccessibilityLabel(item.name)
        needsDisplay = true
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func accessibilityPerformPress() -> Bool { onClick?(self); return true }

    override func draw(_ dirtyRect: NSRect) {
        let colors = themeColors
        if item.enabled && isHovered {
            colors.hover.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: Theme.buttonRadius, yRadius: Theme.buttonRadius).fill()
        }
        let side: CGFloat = 16
        let rect = NSRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
        if let icon = item.icon {
            icon.draw(in: rect, from: .zero, operation: .sourceOver, fraction: item.enabled ? 1 : 0.45)
        } else if let symbol = Theme.symbol("puzzlepiece.extension.fill", size: 12) {
            symbol.tinted(colors.fg2).draw(in: rect.insetBy(dx: 1, dy: 1))
        }
        guard !item.badge.isEmpty else { return }
        let text = NSAttributedString(string: String(item.badge.prefix(4)), attributes: [
            .font: NSFont.systemFont(ofSize: 8, weight: .bold), .foregroundColor: NSColor.white,
        ])
        let size = text.size()
        let badge = NSRect(x: bounds.width - size.width - 5, y: 1, width: size.width + 4, height: 10)
        NSColor.systemRed.setFill()
        NSBezierPath(roundedRect: badge, xRadius: 3, yRadius: 3).fill()
        text.draw(at: NSPoint(x: badge.minX + 2, y: badge.minY + (badge.height - size.height) / 2))
    }

    override func mouseUp(with event: NSEvent) {
        guard item.enabled, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onClick?(self)
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let menu = menuProvider?() else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }
}

/// パズルのアイコンから開く一覧（3.2）
@MainActor
final class ExtensionsMenuModel: ObservableObject {
    @Published var items: [ExtensionItem] = []
    var onRun: ((UUID) -> Void)?
    var onPin: ((UUID, Bool) -> Void)?
    var onOptions: ((UUID) -> Void)?
    var onSiteAccess: ((UUID, ExtensionRecord.SiteAccess) -> Void)?
    var onRemove: ((UUID) -> Void)?
    var onManage: (() -> Void)?
}

struct ExtensionsMenuView: View {
    @ObservedObject var model: ExtensionsMenuModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(String(localized: "拡張機能")).font(.system(size: 13, weight: .semibold)).padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 6)
            Divider()
            if model.items.isEmpty {
                Text(String(localized: "このプロファイルには拡張機能がありません")).font(.system(size: 12)).foregroundStyle(.secondary)
                    .padding(12)
            } else {
                let active = model.items.filter(\.active)
                let others = model.items.filter { !$0.active }
                if !active.isEmpty { section(String(localized: "このサイトで動いているもの"), active) }
                if !others.isEmpty { section(active.isEmpty ? nil : String(localized: "ほかの拡張機能"), others) }
            }
            Divider()
            Button { model.onManage?() } label: {
                Label(String(localized: "拡張機能を管理"), systemImage: "gearshape").frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain).padding(.horizontal, 12).padding(.vertical, 8)
        }
        .frame(width: 300)
    }

    @ViewBuilder private func section(_ title: String?, _ items: [ExtensionItem]) -> some View {
        if let title {
            Text(title).font(.system(size: 11)).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 2)
        }
        ForEach(items) { item in row(item) }
    }

    private func row(_ item: ExtensionItem) -> some View {
        HStack(spacing: 8) {
            Button { model.onRun?(item.id) } label: {
                HStack(spacing: 8) {
                    Group {
                        if let icon = item.icon { Image(nsImage: icon).resizable() } else { Image(systemName: "puzzlepiece.extension.fill") }
                    }
                    .frame(width: 16, height: 16)
                    Text(item.name).lineLimit(1).truncationMode(.tail)
                    if !item.badge.isEmpty {
                        Text(item.badge).font(.system(size: 9, weight: .bold)).foregroundStyle(.white).padding(.horizontal, 3).background(Color.red, in: .rect(cornerRadius: 3))
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(!item.enabled)
            Button { model.onPin?(item.id, !item.pinned) } label: {
                Image(systemName: item.pinned ? "pin.fill" : "pin").foregroundStyle(item.pinned ? Color.accentColor : .secondary)
            }
            .buttonStyle(.plain).help(item.pinned ? String(localized: "URL バーから外す") : String(localized: "URL バーに固定する"))
            Menu {
                if item.hasOptions { Button(String(localized: "オプション…")) { model.onOptions?(item.id) } }
                Menu(String(localized: "サイトへのアクセス")) {
                    Toggle(String(localized: "求めたサイトすべて"), isOn: Binding(get: { item.siteAccess == .requested }, set: { _ in model.onSiteAccess?(item.id, .requested) }))
                    Toggle(String(localized: "押したときだけ"), isOn: Binding(get: { item.siteAccess == .onClick }, set: { _ in model.onSiteAccess?(item.id, .onClick) }))
                }
                Button(String(localized: "拡張機能を管理…")) { model.onManage?() }
                Divider()
                Button(String(localized: "外す…")) { model.onRemove?(item.id) }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 22)
        }
        .padding(.horizontal, 12).padding(.vertical, 5)
    }
}

/// 選ばれたら閉包を呼ぶメニューの項目（右クリックのメニュー）
@MainActor
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, _ handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    @objc private func run() { handler() }
}
