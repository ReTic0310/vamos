import Foundation

/// 登録可能なドメインの判定（10.2、N-03）。同梱した Public Suffix List を使う。
/// ホスト名は Punycode（ASCII）で扱う。リストの国際化ドメイン名の規則は、読み込むときに Punycode にする
final class PublicSuffixList: Sendable {
    static let shared: PublicSuffixList = {
        let url = Bundle.main.url(forResource: "public_suffix_list", withExtension: "dat")
        let text = url.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        return PublicSuffixList(text: text)
    }()

    private let rules: Set<String>
    private let wildcards: Set<String>
    private let exceptions: Set<String>

    init(text: String) {
        var rules = Set<String>(), wildcards = Set<String>(), exceptions = Set<String>()
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("//") else { continue }
            let rule = line.split(separator: " ").first.map(String.init) ?? line
            if rule.hasPrefix("!") {
                exceptions.insert(Self.ascii(String(rule.dropFirst())))
            } else if rule.hasPrefix("*.") {
                wildcards.insert(Self.ascii(String(rule.dropFirst(2))))
            } else {
                rules.insert(Self.ascii(rule))
            }
        }
        self.rules = rules
        self.wildcards = wildcards
        self.exceptions = exceptions
    }

    /// 公開サフィックスのラベル数。どの規則にも当たらなければ 1（既定の規則 `*`）
    private func suffixLength(_ labels: [Substring]) -> Int {
        var best = 1
        for i in labels.indices {
            let candidate = labels[i...].joined(separator: ".")
            let length = labels.count - i
            if exceptions.contains(candidate) { return length - 1 }
            if rules.contains(candidate) { best = max(best, length) }
            if i + 1 < labels.count, wildcards.contains(labels[(i + 1)...].joined(separator: ".")) {
                best = max(best, length)
            }
        }
        return best
    }

    /// 例：`www.example.co.jp` → `example.co.jp`。IP アドレスや公開サフィックスそのものは nil
    func registrableDomain(of host: String) -> String? {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !host.isEmpty, !Self.isIPAddress(host) else { return nil }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.contains(where: \.isEmpty) else { return nil }
        let length = suffixLength(labels)
        guard labels.count > length else { return nil }
        return labels.suffix(length + 1).joined(separator: ".")
    }

    func isPublicSuffix(_ host: String) -> Bool {
        let host = host.lowercased()
        guard !host.isEmpty, !Self.isIPAddress(host) else { return false }
        let labels = host.split(separator: ".")
        return suffixLength(labels) == labels.count
    }

    static func isIPAddress(_ host: String) -> Bool {
        host.contains(":") || host.split(separator: ".").allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
    }

    private static func ascii(_ domain: String) -> String {
        domain.split(separator: ".").map { label in
            label.allSatisfy(\.isASCII) ? label.lowercased() : "xn--" + Punycode.encode(label.lowercased())
        }.joined(separator: ".")
    }
}

/// RFC 3492 の Punycode の符号化（ラベル 1 つ分）
enum Punycode {
    static func encode(_ input: String) -> String {
        let base = 36, tMin = 1, tMax = 26, skew = 38, damp = 700
        let scalars = input.unicodeScalars.map { Int($0.value) }
        var output = String(String.UnicodeScalarView(input.unicodeScalars.filter(\.isASCII)))
        let basicCount = output.count
        var handled = basicCount
        if basicCount > 0 { output.append("-") }
        var n = 128, delta = 0, bias = 72

        func adapt(_ delta: Int, _ count: Int, _ first: Bool) -> Int {
            var delta = first ? delta / damp : delta / 2
            delta += delta / count
            var k = 0
            while delta > ((base - tMin) * tMax) / 2 {
                delta /= base - tMin
                k += base
            }
            return k + (base - tMin + 1) * delta / (delta + skew)
        }
        func digit(_ d: Int) -> Character {
            Character(UnicodeScalar(UInt8(d < 26 ? d + 97 : d + 22)))
        }

        while handled < scalars.count {
            let m = scalars.filter { $0 >= n }.min()!
            delta += (m - n) * (handled + 1)
            n = m
            for c in scalars {
                if c < n { delta += 1 }
                if c == n {
                    var q = delta
                    var k = base
                    while true {
                        let t = k <= bias ? tMin : (k >= bias + tMax ? tMax : k - bias)
                        if q < t { break }
                        output.append(digit(t + (q - t) % (base - t)))
                        q = (q - t) / (base - t)
                        k += base
                    }
                    output.append(digit(q))
                    bias = adapt(delta, handled + 1, handled == basicCount)
                    delta = 0
                    handled += 1
                }
            }
            delta += 1
            n += 1
        }
        return output
    }
}
