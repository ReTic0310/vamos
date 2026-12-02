import Foundation
import Testing
@testable import Vamos

/// Roa の lib/theme.js と同じ値になること（期待値は Roa の themeTokens の出力）
struct SpacePaletteTests {
    @Test func lightMidTone() {
        let p = SpacePalette.make(base: "#7a8aa6", dark: false)
        #expect(p.stops == ["#a9b4c6", "#96a3b9", "#909cb2"])
        #expect(p.onLight == false)
        #expect(p.fg == "#e0e2e6")
        #expect(p.accent == "#7a8aa6")
        #expect(abs(p.grainOpacity - 0.044) < 0.0001)
    }

    @Test func darkLavender() {
        let p = SpacePalette.make(base: "#a493e0", dark: true)
        #expect(p.stops == ["#38324a", "#2d2740", "#252034"])
        #expect(p.fg == "#dfdbeb")
        #expect(p.locations == [0, 0.45, 1])
    }

    @Test func blackIsLiftedToGray() {
        let p = SpacePalette.make(base: "#000000", dark: true)
        #expect(p.stops == ["#333333", "#282828", "#212121"])
        #expect(p.accent == "#949494")
    }

    @Test func lightYellowHasDarkText() {
        let p = SpacePalette.make(base: "#E8C25E", dark: false)
        #expect(p.stops == ["#f0d897", "#edcf80", "#e4c77b"])
        #expect(p.onLight)
        #expect(p.fg == "#291e00")
    }

    @Test func swatchesAreLightInLightMode() {
        for hex in SpaceColor.swatches {
            #expect(SpacePalette.make(base: hex, dark: false).onLight, "\(hex)")
            #expect(!SpacePalette.make(base: hex, dark: true).onLight, "\(hex)")
        }
    }

    @Test func normalizesInput() {
        #expect(ColorMath.normalize("#ABC") == "#aabbcc")
        #expect(ColorMath.normalize("zzz") == "#808080")
    }
}

struct SpaceColorMigrationTests {
    @Test func legacyColorsAreReplaced() {
        #expect(SpaceColor.migrated("#7A8AA6") == SpaceColor.swatches[0])
        #expect(SpaceColor.migrated("#7a8aa6") == SpaceColor.swatches[0])
        #expect(SpaceColor.migrated("#123456") == "#123456")
        var state = BrowserState.initial()
        state.spaces[0].color = "#C26B6B"
        #expect(state.repaired().spaces[0].color == SpaceColor.swatches[1])
    }

    @Test func oldSettingsWithoutURLBarDecode() throws {
        let json = #"{"searchEngine":"google","suggestions":true,"sidebarWidth":250,"sidebarPinned":false}"#
        let settings = try JSONDecoder().decode(Settings.self, from: Data(json.utf8))
        #expect(settings.urlBar == .hover)
        #expect(settings.sidebarWidth == 250)
        #expect(settings.sidebarPinned == false)
        #expect(settings.archiveAfterHours == nil)
    }
}
