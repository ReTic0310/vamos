import Foundation

/// サイトごとの拡大率（9.0）。プロファイルごとに、ホスト名をキーに持つ。100% のものは持たない。
/// キーは登録可能なドメインではなくホスト名そのもの（Chrome と同じ）：`docs.example.com` と `mail.example.com` は
/// 別のアプリで、文字の大きさの好みも違うことが多い。ホストごとなら、片方を変えてももう一方は動かない
enum SiteZoom {
    /// ⌘+ / ⌘- で進む段（Safari・Chrome とほぼ同じ）
    static let steps: [Double] = [0.5, 0.67, 0.75, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3]
    static let range: ClosedRange<Double> = 0.25...5

    /// 覚える先のキー。http・https のページだけ（about:blank・file・data などは覚えない）
    static func key(for url: URL?) -> String? {
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty else { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        return host.isEmpty ? nil : host
    }

    static func zoomedIn(from current: Double) -> Double {
        steps.first { $0 > current + 0.001 } ?? steps.last!
    }

    static func zoomedOut(from current: Double) -> Double {
        steps.last { $0 < current - 0.001 } ?? steps.first!
    }

    /// 覚えておく値か。数でない値・範囲の外は捨てる
    static func isValid(_ value: Double) -> Bool {
        value.isFinite && range.contains(value)
    }

    static func isDefault(_ value: Double) -> Bool {
        abs(value - 1) < 0.001
    }

    /// 表示用（「125%」）
    static func percent(_ value: Double) -> String {
        // 数でない値・極端な値で Int への変換が止まらないように、範囲に収めてから
        "\(Int((value.isFinite ? min(max(value, 0), 100) * 100 : 100).rounded()))%"
    }
}

extension BrowserState {
    /// そのプロファイルで、その URL のサイトに覚えた拡大率。なければ 1
    func zoom(profileID: UUID, url: URL?) -> Double {
        guard let key = SiteZoom.key(for: url) else { return 1 }
        return profile(profileID)?.zoom?[key] ?? 1
    }
}
