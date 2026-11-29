import CoreGraphics
import Testing
@testable import TrayCore

@Test func darkPixelsAreLeftUntouched() {
    for luma in stride(from: CGFloat(0), through: 106, by: 2) {
        #expect(MenuBarScrim.darkening(luma: luma) == 0)
    }
    #expect(MenuBarScrim.darkening(luma: 150) > 25)
}

@Test func darkeningGrowsWithBrightness() {
    var previous: CGFloat = 0
    for luma in stride(from: CGFloat(100), through: 255, by: 1) {
        let value = MenuBarScrim.darkening(luma: luma)
        #expect(value >= previous)
        previous = value
    }
    // A white pixel keeps most of its brightness at full strength.
    #expect(previous < 100)
}

@Test func profileFadesOutBelowTheMenuBar() {
    let scrim = MenuBarScrim(menuBarHeight: 39, scrimHeight: 99)
    #expect(abs(scrim.profile(atDepth: 0.5) - 1) < 0.01)
    #expect(scrim.profile(atDepth: 99) == 0)
    #expect(scrim.profile(atDepth: 150) == 0)
    #expect(scrim.profile(atDepth: -1) == 0)
    var previous: CGFloat = 1
    for depth in stride(from: CGFloat(0.5), to: 99, by: 0.5) {
        let value = scrim.profile(atDepth: depth)
        #expect(value <= previous + 0.002)
        previous = value
    }
}

@Test func profileFollowsEachDisplaysMenuBarHeight() {
    let tall = MenuBarScrim(menuBarHeight: 39, scrimHeight: 99)
    let short = MenuBarScrim(menuBarHeight: 30, scrimHeight: 91)
    // The menu bar bottom and the fade below it line up across displays.
    #expect(abs(tall.profile(atDepth: 39) - short.profile(atDepth: 30)) < 0.001)
    #expect(abs(tall.profile(atDepth: 69) - short.profile(atDepth: 60.5)) < 0.01)
    #expect(short.profile(atDepth: 91) == 0)
    // Degenerate geometry disables the effect instead of guessing.
    #expect(MenuBarScrim(menuBarHeight: 30, scrimHeight: 30).profile(atDepth: 10) == 0)
    #expect(MenuBarScrim(menuBarHeight: 0, scrimHeight: 91).profile(atDepth: 10) == 0)
}

private func buffer(_ color: (UInt8, UInt8, UInt8, UInt8), width: Int, height: Int) -> [UInt8] {
    (0..<(width * height)).flatMap { _ in [color.0, color.1, color.2, color.3] }
}

@Test func applySubtractsTheSameAmountFromEveryChannel() {
    let scrim = MenuBarScrim(menuBarHeight: 39, scrimHeight: 99)
    var pixels = buffer((200, 210, 240, 255), width: 3, height: 4)
    pixels.withUnsafeMutableBufferPointer {
        scrim.apply(to: $0.baseAddress!, width: 3, height: 4, bytesPerRow: 12, top: 39, rowHeight: 0.5)
    }
    let luma = MenuBarScrim.luma(red: 200, green: 210, blue: 240)
    for row in 0..<4 {
        let expected = scrim.darkening(luma: luma, depth: 39 + (CGFloat(row) + 0.5) * 0.5)
        let offset = row * 12
        let lost = 200 - CGFloat(pixels[offset])
        #expect(abs(lost - expected) <= 1)
        #expect(210 - Int(pixels[offset + 1]) == 200 - Int(pixels[offset]))
        #expect(240 - Int(pixels[offset + 2]) == 200 - Int(pixels[offset]))
        #expect(pixels[offset + 3] == 255)
    }
}

@Test func applyLeavesDarkTransparentAndUnshadedRowsAlone() {
    let scrim = MenuBarScrim(menuBarHeight: 30, scrimHeight: 91)
    var dark = buffer((40, 60, 120, 255), width: 4, height: 4)
    let original = dark
    dark.withUnsafeMutableBufferPointer {
        scrim.apply(to: $0.baseAddress!, width: 4, height: 4, bytesPerRow: 16, top: 30, rowHeight: 1)
    }
    #expect(dark == original)

    var clear = buffer((0, 0, 0, 0), width: 2, height: 2)
    clear.withUnsafeMutableBufferPointer {
        scrim.apply(to: $0.baseAddress!, width: 2, height: 2, bytesPerRow: 8, top: 30, rowHeight: 1)
    }
    #expect(clear.allSatisfy { $0 == 0 })

    var below = buffer((230, 230, 230, 255), width: 2, height: 2)
    let unshaded = below
    below.withUnsafeMutableBufferPointer {
        scrim.apply(to: $0.baseAddress!, width: 2, height: 2, bytesPerRow: 8, top: 95, rowHeight: 1)
    }
    #expect(below == unshaded)

    var off = buffer((230, 230, 230, 255), width: 2, height: 2)
    let light = off
    off.withUnsafeMutableBufferPointer {
        MenuBarScrim(menuBarHeight: 30, scrimHeight: 91, strength: 0)
            .apply(to: $0.baseAddress!, width: 2, height: 2, bytesPerRow: 8, top: 30, rowHeight: 1)
    }
    #expect(off == light)
}

private func samples(strength: CGFloat, colors: [(CGFloat, CGFloat, CGFloat)]) -> [ScrimSample] {
    let model = MenuBarScrim(menuBarHeight: 30, scrimHeight: 91, strength: strength)
    return colors.enumerated().map { index, color in
        let depth = 1.5 + CGFloat(index % 6)
        let loss = model.darkening(luma: MenuBarScrim.luma(red: color.0, green: color.1, blue: color.2), depth: depth)
        return ScrimSample(raw: color, display: (color.0 - loss, color.1 - loss, color.2 - loss), depth: depth)
    }
}

@Test func estimatesStrengthFromLightPixels() {
    let light = (0..<120).map { i in (CGFloat(150 + i % 90), CGFloat(160 + i % 80), CGFloat(230)) }
    for strength in [CGFloat(0.4), 1, 1.3] {
        let estimate = MenuBarScrim.estimateStrength(samples: samples(strength: strength, colors: light),
                                                     menuBarHeight: 30, scrimHeight: 91)
        #expect(estimate.map { abs($0 - strength) < 0.03 } == true)
    }
    // No visible scrim on a light strip means the effect is off.
    let none = MenuBarScrim.estimateStrength(samples: samples(strength: 0, colors: light),
                                             menuBarHeight: 30, scrimHeight: 91)
    #expect(none.map { $0 < MenuBarScrim.minimumStrength } == true)
}

@Test func darkOrSparseSamplesCannotDetermineStrength() {
    let dark = (0..<200).map { _ in (CGFloat(40), CGFloat(70), CGFloat(140)) }
    #expect(MenuBarScrim.estimateStrength(samples: samples(strength: 1, colors: dark),
                                          menuBarHeight: 30, scrimHeight: 91) == nil)
    let few = (0..<10).map { _ in (CGFloat(220), CGFloat(220), CGFloat(230)) }
    #expect(MenuBarScrim.estimateStrength(samples: samples(strength: 1, colors: few),
                                          menuBarHeight: 30, scrimHeight: 91) == nil)
}

@Test func strengthEstimateIgnoresOverlaysInTheStrip() {
    let light = (0..<160).map { i in (CGFloat(170 + i % 60), CGFloat(180 + i % 50), CGFloat(235)) }
    var mixed = samples(strength: 1, colors: light)
    // A desktop icon or similar overlay: a few pixels that differ wildly.
    for index in stride(from: 0, to: mixed.count, by: 5) {
        mixed[index].display = (20, 20, 20)
    }
    let estimate = MenuBarScrim.estimateStrength(samples: mixed, menuBarHeight: 30, scrimHeight: 91)
    #expect(estimate.map { abs($0 - 1) < 0.05 } == true)
}
