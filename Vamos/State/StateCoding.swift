import Foundation

// state.json の書き方（7.1、13 章）。日時は UTC の ISO 8601 で書く。
// ファイルの読み書き・控え・版の移行は StateStore が受け持つ。
// 数でない小数（NaN・無限大）は文字列で書く。投げると、それ以後の変更がひとつも保存されなくなる
enum StateCoding {
    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return decoder
    }
}
