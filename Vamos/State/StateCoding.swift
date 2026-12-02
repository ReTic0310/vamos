import Foundation

// state.json の書き方（7.1、13 章）。日時は UTC の ISO 8601 で書く。
// ファイルの読み書き・控え・版の移行は StateStore（未実装）が受け持つ。
enum StateCoding {
    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
