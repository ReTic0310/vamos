import Foundation

/// Space の色から、Arc と同じ作りの色の組を作る（10.3）。
/// Roa の `lib/theme.js`（Arc の StorableSidebar.json の windowTheme から逆算したもの）を移したもの。
/// 色は `#RRGGBB` の文字列で扱い、画面の部品には `ThemeColors` で渡す
struct SpacePalette: Equatable, Sendable {
    /// ダークの外観で作ったか
    var isDark: Bool
    /// 地が明るい（文字を暗くする）
    var onLight: Bool
    /// 左上から右下へのグラデーション（160°）
    var stops: [String]
    var locations: [Double]
    /// 地の平均の色
    var solid: String
    /// 粒子の濃さ
    var grainOpacity: Double
    /// 文字の色
    var fg: String
    /// 強調の色
    var accent: String

    /// 2・3 色を選んだ Space：それぞれの色を同じ作りで地の色にし、その順に並べたグラデーションにする。1 色なら `make(base:)` と同じ
    static func make(colors: [String], dark: Bool, intensity: Double = 0.8, grain: Double = 0.2) -> SpacePalette {
        guard let first = colors.first else { return make(base: "#808080", dark: dark, intensity: intensity, grain: grain) }
        var palette = make(base: first, dark: dark, intensity: intensity, grain: grain)
        guard colors.count > 1 else { return palette }
        let tones = colors.map { make(base: $0, dark: dark, intensity: intensity, grain: grain).solid }
        palette.stops = tones
        palette.locations = tones.indices.map { Double($0) / Double(tones.count - 1) }
        var average = tones[0]
        for (i, tone) in tones.enumerated().dropFirst() { average = ColorMath.mix(average, tone, 1 / Double(i + 1)) }
        palette.solid = average
        let onLight = ColorMath.luminance(average) > 0.42
        if onLight != palette.onLight {
            palette.onLight = onLight
            palette.fg = onLight ? ColorMath.mix(average, "#000000", 0.85) : ColorMath.mix(average, "#ffffff", 0.88)
        }
        return palette
    }

    /// `intensity` は色の濃さ（0〜1、Arc の既定は 0.8）。`grain` は粒子の量（0〜1）
    static func make(base: String, dark: Bool, intensity: Double = 0.8, grain: Double = 0.2) -> SpacePalette {
        let base = ColorMath.normalize(base)
        let b = ColorMath.hsl(base)
        let gray = b.s < 0.02
        let shadedDark = HSL(h: b.h, s: b.l > 0.5 ? ColorMath.clamp(b.s * 1.6) : b.s, l: b.l <= 0.3 ? b.l : ColorMath.clamp(b.l * 0.5, 0.24, 0.38))
        let midTone = ColorMath.hex(HSL(h: b.h, s: b.s, l: max(b.l, gray ? 0.58 : 0.43)))
        let soft = gray ? 0 : b.s * 0.5
        let lightTitle = ColorMath.hex(HSL(h: b.h, s: shadedDark.s, l: gray ? 0 : 0.08))
        let darkTitle = ColorMath.hex(HSL(h: b.h, s: b.s * 0.5, l: 0.89))
        let semanticBackground = dark
            ? ColorMath.hex(HSL(h: b.h, s: shadedDark.s, l: gray ? min(b.l, 0.08) : 0.08))
            : ColorMath.hex(HSL(h: b.h, s: soft, l: 0.92))

        let intensity = ColorMath.clamp(intensity)
        // ダーク：どの色を選んでも暗いトーンにして色味だけを残す。真っ黒に近ければ Arc と同じ #2b2b2b 寄りの灰色へ
        let tone: String
        if dark {
            let h = ColorMath.hsl(ColorMath.mix(base, semanticBackground, ColorMath.clamp(0.38 + (1 - intensity) * 0.55)))
            let toned = ColorMath.hex(HSL(h: h.h, s: h.s * (0.55 + 0.45 * intensity), l: min(h.l, 0.17 + 0.04 * intensity)))
            tone = ColorMath.luminance(toned) < 0.012 ? ColorMath.mix(toned, "#2b2b2b", 0.92) : toned
        } else {
            tone = ColorMath.mix(base, "#ffffff", ColorMath.clamp(0.06 + (1 - intensity) * 0.75))
        }
        let stops = dark
            ? [ColorMath.mix(tone, "#ffffff", 0.05), tone, ColorMath.mix(tone, "#000000", 0.18)]
            : [ColorMath.mix(tone, "#ffffff", 0.18), tone, ColorMath.mix(tone, "#000000", 0.04)]
        let onLight = ColorMath.luminance(tone) > 0.42
        return SpacePalette(
            isDark: dark,
            onLight: onLight,
            stops: stops,
            locations: dark ? [0, 0.45, 1] : [0, 0.55, 1],
            solid: tone,
            grainOpacity: ColorMath.clamp(grain) * (dark ? 0.16 : 0.22),
            fg: onLight ? lightTitle : darkTitle,
            accent: dark ? midTone : base
        )
    }
}

struct HSL: Equatable, Sendable {
    var h: Double
    var s: Double
    var l: Double
}

/// 色の計算（sRGB の 0〜255 と HSL）
enum ColorMath {
    static func clamp(_ v: Double, _ a: Double = 0, _ b: Double = 1) -> Double { min(b, max(a, v)) }

    /// `#abc` や大文字も受け、`#rrggbb` にそろえる。読めなければ灰色
    static func normalize(_ hex: String) -> String {
        var h = hex.trimmingCharacters(in: .whitespaces).lowercased()
        if h.hasPrefix("#") { h.removeFirst() }
        if h.count == 3 { h = h.map { "\($0)\($0)" }.joined() }
        guard h.count == 6, UInt32(h, radix: 16) != nil else { return "#808080" }
        return "#" + h
    }

    static func rgb(_ hex: String) -> (r: Double, g: Double, b: Double) {
        let n = UInt32(normalize(hex).dropFirst(), radix: 16) ?? 0x808080
        return (Double((n >> 16) & 255), Double((n >> 8) & 255), Double(n & 255))
    }

    static func hex(_ r: Double, _ g: Double, _ b: Double) -> String {
        "#" + [r, g, b].map { String(format: "%02x", Int(clamp($0, 0, 255).rounded())) }.joined()
    }

    static func hsl(_ hex: String) -> HSL {
        let (r0, g0, b0) = rgb(hex)
        let r = r0 / 255, g = g0 / 255, b = b0 / 255
        let maxV = max(r, g, b), minV = min(r, g, b)
        let l = (maxV + minV) / 2
        guard maxV != minV else { return HSL(h: 0, s: 0, l: l) }
        let d = maxV - minV
        let s = l > 0.5 ? d / (2 - maxV - minV) : d / (maxV + minV)
        var h: Double
        if maxV == r { h = (g - b) / d + (g < b ? 6 : 0) } else if maxV == g { h = (b - r) / d + 2 } else { h = (r - g) / d + 4 }
        h *= 60
        return HSL(h: h, s: s, l: l)
    }

    static func hex(_ hsl: HSL) -> String {
        let s = clamp(hsl.s), l = clamp(hsl.l)
        let h = (hsl.h.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360) / 360
        guard s > 0 else { return hex(l * 255, l * 255, l * 255) }
        let q = l < 0.5 ? l * (1 + s) : l + s - l * s
        let p = 2 * l - q
        func f(_ t0: Double) -> Double {
            var t = t0
            if t < 0 { t += 1 }
            if t > 1 { t -= 1 }
            if t < 1.0 / 6 { return p + (q - p) * 6 * t }
            if t < 1.0 / 2 { return q }
            if t < 2.0 / 3 { return p + (q - p) * (2.0 / 3 - t) * 6 }
            return p
        }
        return hex(f(h + 1.0 / 3) * 255, f(h) * 255, f(h - 1.0 / 3) * 255)
    }

    static func mix(_ a: String, _ b: String, _ t: Double) -> String {
        let x = rgb(a), y = rgb(b)
        return hex(x.r + (y.r - x.r) * t, x.g + (y.g - x.g) * t, x.b + (y.b - x.b) * t)
    }

    /// 相対輝度（WCAG）
    static func luminance(_ hex: String) -> Double {
        let (r, g, b) = rgb(hex)
        func f(_ c: Double) -> Double {
            let c = c / 255
            return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * f(r) + 0.7152 * f(g) + 0.0722 * f(b)
    }
}
