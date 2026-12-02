import AppKit

extension NSPasteboard.PasteboardType {
    /// サイドバーの項目（タブかフォルダ）の ID を運ぶ
    static let vamosItem = NSPasteboard.PasteboardType("com.reticlab.vamos.item")
}

@MainActor
enum SidebarDrag {
    static func item(_ id: UUID) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(id.uuidString, forType: .vamosItem)
        return item
    }

    static func id(from info: any NSDraggingInfo) -> UUID? {
        info.draggingPasteboard.string(forType: .vamosItem).flatMap(UUID.init(uuidString:))
    }
}
