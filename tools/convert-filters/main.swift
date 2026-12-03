import Foundation

// 使い方: convert-filters <入力のフォルダ> <出力のフォルダ>
// <入力>/<名前>.txt（FilterSource.all の各リスト）から、<出力>/rules-<n>.json（WebKit の規則）、
// <出力>/scriptlets.json（スクリプトの差し込みの索引）、<出力>/blocker-manifest.json（目録）を作る（9.10）

let arguments = CommandLine.arguments
// `--sources`：取りに行くリストの名前と URL を 1 行ずつ出す（update-blocker.sh が使う）
if arguments.count == 2, arguments[1] == "--sources" {
    for source in FilterSource.all { print("\(source.name) \(source.url.absoluteString)") }
    exit(0)
}
guard arguments.count == 3 else {
    FileHandle.standardError.write(Data("使い方: convert-filters <入力> <出力>\n".utf8))
    exit(2)
}
let input = URL(filePath: arguments[1])
let output = URL(filePath: arguments[2])
let start = Date()
let inputs = try FilterSource.all.map { source in
    BlockerBuild.Input(source: source, text: try String(contentsOf: input.appending(path: "\(source.name).txt"), encoding: .utf8))
}
let result = BlockerBuild.build(inputs)
print(String(format: "変換：%.1f 秒", Date().timeIntervalSince(start)))

// 古い規則のファイルを消す
for file in (try? FileManager.default.contentsOfDirectory(atPath: output.path)) ?? [] where file.hasSuffix(".json") {
    try FileManager.default.removeItem(at: output.appending(path: file))
}
var parts: [String] = []
for (index, part) in result.parts.enumerated() {
    let name = "rules-\(index + 1)"
    try BlockerBuild.encode(part).write(to: output.appending(path: "\(name).json"), atomically: true, encoding: .utf8)
    parts.append(name)
    print("\(name): 規則 \(part.count)")
}
let encoder = JSONEncoder()
encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
try encoder.encode(result.scriptlets).write(to: output.appending(path: "\(BlockerManifest.scriptletFile).json"), options: .atomic)
for list in result.lists {
    print("\(list.name): 規則 \(list.rules)、スクリプト \(list.scriptlets ?? 0)、捨てた行 \(list.discarded)、版 \(list.version)")
}
print("スクリプトの差し込み：呼び出し \(result.scriptlets.calls.count)、規則 \(result.scriptlets.filters.count)、扱わなかった \(result.scriptlets.discarded)")
let formatter = DateFormatter()
formatter.locale = Locale(identifier: "en_US_POSIX")
formatter.timeZone = TimeZone(identifier: "UTC")
formatter.dateFormat = "yyyyMMddHHmm"
let now = Date()
let manifest = BlockerManifest(converter: FilterConverter.version, generation: "b\(formatter.string(from: now))", parts: parts, lists: result.lists, built: now)
encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes, .sortedKeys]
encoder.dateEncodingStrategy = .iso8601
try encoder.encode(manifest).write(to: output.appending(path: "blocker-manifest.json"), options: .atomic)
