import AppKit

/// Space のアイコン（9.2）。Arc と同じく、絵文字か記号（SF Symbols）を 1 つ選ぶ。
/// 保存の形は `emoji:😀` か `symbol:star.fill`。読めないもの・この macOS にない記号は、ないものとして丸い印に戻す
enum SpaceIcon: Equatable {
    case emoji(String)
    case symbol(String)

    init?(_ raw: String?) {
        guard let raw else { return nil }
        if raw.hasPrefix("emoji:") {
            let value = String(raw.dropFirst(6))
            guard !value.isEmpty else { return nil }
            self = .emoji(value)
        } else if raw.hasPrefix("symbol:") {
            let value = String(raw.dropFirst(7))
            guard NSImage(systemSymbolName: value, accessibilityDescription: nil) != nil else { return nil }
            self = .symbol(value)
        } else {
            return nil
        }
    }

    var raw: String {
        switch self {
        case .emoji(let value): "emoji:" + value
        case .symbol(let value): "symbol:" + value
        }
    }

    /// `rect` の真ん中に描く。記号は `color` で塗る
    @MainActor
    func draw(in rect: NSRect, size: CGFloat, color: NSColor) {
        switch self {
        case .emoji(let value):
            let text = NSAttributedString(string: value, attributes: [.font: NSFont.systemFont(ofSize: size)])
            let textSize = text.size()
            text.draw(at: NSPoint(x: rect.midX - textSize.width / 2, y: rect.midY - textSize.height / 2))
        case .symbol(let name):
            guard let image = Theme.symbol(name, size: size * 0.86, weight: .semibold)?.tinted(color) else { return }
            image.draw(in: NSRect(x: rect.midX - image.size.width / 2, y: rect.midY - image.size.height / 2, width: image.size.width, height: image.size.height))
        }
    }

    /// 選べる記号（Arc の Icon の欄にならう。この macOS にないものは外す）
    static let symbols: [String] = [
        "star.fill", "bookmark.fill", "heart.fill", "flag.fill", "bolt.fill", "triangle.fill", "asterisk", "bell.fill",
        "lightbulb.fill", "seal.fill", "square.grid.2x2.fill", "circle.grid.3x3.fill", "square.3.layers.3d", "cylinder.split.1x2.fill", "tray.full.fill", "square.on.square.fill",
        "folder.fill", "tray.fill", "calendar", "envelope.fill", "checkmark.square.fill", "doc.fill", "book.fill", "ellipsis.bubble.fill",
        "person.2.fill", "apple.terminal.fill", "wrench.and.screwdriver.fill", "square.fill", "oval.fill", "circle.fill", "moon.fill", "sun.max.fill",
        "globe.americas.fill", "leaf.fill", "cloud.fill", "pawprint.fill", "basket.fill", "gift.fill", "bed.double.fill", "fork.knife",
        "dumbbell.fill", "airplane", "music.note", "paintpalette.fill", "video.fill", "bandage.fill", "chevron.left.forwardslash.chevron.right", "baseball.fill",
        "cloud", "map.fill", "flame.fill", "birthdaycake.fill", "theatermasks.fill", "scroll.fill", "hand.thumbsup.fill", "tram.fill",
        "graduationcap.fill", "briefcase.fill", "cart.fill", "house.fill", "gamecontroller.fill", "camera.fill", "cup.and.saucer.fill", "sparkles",
    ].filter { NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil }

    /// 選べる絵文字
    static let emojis: [String] = [
        "😀", "😎", "🥳", "🤓", "😴", "🤖", "👻", "👾",
        "🐶", "🐱", "🦊", "🐼", "🐸", "🐙", "🦄", "🐝",
        "🍎", "🍋", "🍑", "🍕", "🍣", "🍜", "☕️", "🍺",
        "⚽️", "🏀", "🎾", "🎮", "🎧", "🎨", "🎬", "📚",
        "💼", "💻", "📱", "🧪", "🔬", "🛠️", "💡", "📈",
        "🏠", "🏢", "🏫", "🏝️", "⛰️", "🌊", "🌸", "🌵",
        "🌙", "☀️", "⭐️", "🔥", "❄️", "🌈", "⚡️", "🍀",
        "❤️", "🧡", "💛", "💚", "💙", "💜", "🖤", "🤍",
    ]
}
