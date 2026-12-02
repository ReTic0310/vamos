import Foundation

// 使い方: convert-filters <入力のフォルダ> <出力のフォルダ> <名前>...
// <入力>/<名前>.txt（ABP 形式）を <出力>/<名前>.json（WebKit の規則）に変え、<出力>/blocker-manifest.json に版と数を書く（9.10）

struct Manifest: Codable {
    struct List: Codable {
        var name: String
        var version: String
        var rules: Int
        var discarded: Int
    }
    var converter: Int
    var lists: [List]
}

let arguments = CommandLine.arguments
guard arguments.count >= 4 else {
    FileHandle.standardError.write(Data("使い方: convert-filters <入力> <出力> <名前>...\n".utf8))
    exit(2)
}
let input = URL(filePath: arguments[1])
let output = URL(filePath: arguments[2])
let encoder = JSONEncoder()
encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
var lists: [Manifest.List] = []

for name in arguments[3...] {
    let text = try String(contentsOf: input.appending(path: "\(name).txt"), encoding: .utf8)
    let result = FilterConverter.convert(text)
    let parts = FilterConverter.split(result.rules)
    for (index, part) in parts.enumerated() {
        let partName = parts.count == 1 ? name : "\(name)-\(index + 1)"
        try encoder.encode(part).write(to: output.appending(path: "\(partName).json"), options: .atomic)
        lists.append(.init(name: partName, version: result.listVersion ?? "unknown", rules: part.count, discarded: result.discarded))
        print("\(partName): 規則 \(part.count)、捨てた行 \(result.discarded)、版 \(result.listVersion ?? "?")")
    }
}
encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes, .sortedKeys]
try encoder.encode(Manifest(converter: FilterConverter.version, lists: lists)).write(to: output.appending(path: "blocker-manifest.json"), options: .atomic)
