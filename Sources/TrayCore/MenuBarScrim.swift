import CoreGraphics

/// macOS 26 composites a legibility scrim ("underbelly") behind the menu bar.
/// Captures of the wallpaper window alone do not include it, so a shelf drawn
/// from those pixels looks brighter than its surroundings on light wallpapers.
///
/// Measured behaviour: every channel of a pixel loses the same amount, which
/// depends only on that pixel's luma and on its depth below the display top:
///
///     out = in - strength * profile(depth) * darkening(luma(in))
///
/// Pixels darker than about 108/255 are left untouched, which is why dark
/// wallpapers look unaffected. Values are Display P3 encoded 8-bit levels.
public struct MenuBarScrim: Equatable, Sendable {
    /// Height of the native menu bar on this display, in points.
    public var menuBarHeight: CGFloat
    /// Height of the scrim window on this display, in points.
    public var scrimHeight: CGFloat
    /// Live scale of the calibrated effect. 1 matches the calibration.
    public var strength: CGFloat

    public init(menuBarHeight: CGFloat, scrimHeight: CGFloat, strength: CGFloat = 1) {
        self.menuBarHeight = menuBarHeight
        self.scrimHeight = scrimHeight
        self.strength = strength
    }

    /// Below this strength the correction is not worth applying.
    public static let minimumStrength: CGFloat = 0.1

    // Calibrated on a 39 pt menu bar with a 99 pt scrim (macOS 26.6 / Darwin 25.6).
    static let calibratedMenuBar: CGFloat = 39
    static let calibratedScrim: CGFloat = 99

    /// Luma (Rec. 709 weights on encoded levels) to darkening at full profile.
    static let darkeningKnots: [(luma: CGFloat, amount: CGFloat)] = [
        (106, 0.0), (110, 0.3), (114, 3.6), (118, 7.1), (122, 10.1), (126, 13.7), (130, 17.3),
        (134, 20.4), (138, 23.3), (142, 26.6), (146, 29.5), (150, 32.2), (154, 35.0), (158, 37.4),
        (162, 40.2), (166, 42.8), (170, 44.9), (174, 47.5), (178, 49.8), (182, 52.1), (186, 54.1),
        (190, 56.2), (194, 58.0), (198, 59.9), (202, 61.6), (206, 63.5), (210, 65.0), (214, 66.6),
        (218, 67.9), (222, 69.5), (226, 70.8), (230, 72.3), (234, 73.7), (238, 74.6), (242, 75.6),
        (255, 79.0),
    ]

    /// Relative strength every 3 pt of calibrated depth, starting at 0.5 pt.
    static let profileKnots: [CGFloat] = [
        0.998, 0.999, 0.998, 0.998, 0.988, 0.976, 0.959, 0.941, 0.913, 0.887, 0.850,
        0.813, 0.770, 0.725, 0.673, 0.622, 0.568, 0.514, 0.458, 0.404, 0.350, 0.300,
        0.253, 0.208, 0.167, 0.131, 0.098, 0.071, 0.046, 0.029, 0.015, 0.004, 0.000,
    ]

    /// Per-level lookup for `darkening(luma:)`, indexed by rounded luma.
    static let darkeningTable: [Float] = (0...255).map { Float(interpolatedDarkening(CGFloat($0))) }

    static func interpolatedDarkening(_ luma: CGFloat) -> CGFloat {
        let knots = darkeningKnots
        guard let first = knots.first, let last = knots.last else { return 0 }
        if luma <= first.luma { return 0 }
        if luma >= last.luma { return last.amount }
        let upper = knots.firstIndex { $0.luma >= luma } ?? knots.count - 1
        let a = knots[upper - 1], b = knots[upper]
        return a.amount + (b.amount - a.amount) * (luma - a.luma) / (b.luma - a.luma)
    }

    /// Darkening in 8-bit levels at full strength and full profile.
    public static func darkening(luma: CGFloat) -> CGFloat { interpolatedDarkening(luma) }

    public static func luma(red: CGFloat, green: CGFloat, blue: CGFloat) -> CGFloat {
        0.2126 * red + 0.7152 * green + 0.0722 * blue
    }

    /// Vertical profile at `depth` points below the display top. The menu bar
    /// part and the fade below it scale separately, because the scrim extends
    /// about 60 pt below menu bars of different heights.
    public func profile(atDepth depth: CGFloat) -> CGFloat {
        guard menuBarHeight > 0, scrimHeight > menuBarHeight, depth >= 0, depth < scrimHeight else { return 0 }
        let calibrated = depth < menuBarHeight
            ? depth * Self.calibratedMenuBar / menuBarHeight
            : Self.calibratedMenuBar + (depth - menuBarHeight) *
                (Self.calibratedScrim - Self.calibratedMenuBar) / (scrimHeight - menuBarHeight)
        let position = (calibrated - 0.5) / 3
        let knots = Self.profileKnots
        if position <= 0 { return knots[0] }
        let index = Int(position)
        guard index + 1 < knots.count else { return 0 }
        let fraction = position - CGFloat(index)
        return knots[index] + (knots[index + 1] - knots[index]) * fraction
    }

    /// Amount every channel loses at this depth for a pixel of this luma.
    public func darkening(luma: CGFloat, depth: CGFloat) -> CGFloat {
        strength * profile(atDepth: depth) * Self.darkening(luma: luma)
    }

    /// Applies the scrim in place to premultiplied 8-bit RGBA pixels whose
    /// first row is the top of the image. `top` is that row's depth below the
    /// display top and `rowHeight` the height of one pixel row, in points.
    public func apply(to pixels: UnsafeMutablePointer<UInt8>, width: Int, height: Int, bytesPerRow: Int,
                      top: CGFloat, rowHeight: CGFloat) {
        guard strength > 0, width > 0, height > 0 else { return }
        let table = Self.darkeningTable
        let (r, g, b, a) = (0, 1, 2, 3)
        for row in 0..<height {
            let weight = Float(strength * profile(atDepth: top + (CGFloat(row) + 0.5) * rowHeight))
            guard weight > 0.002 else { continue }
            let line = pixels + row * bytesPerRow
            for column in 0..<width {
                let pixel = line + column * 4
                let alpha = Int(pixel[a])
                guard alpha > 0 else { continue }
                let red = Int(pixel[r]), green = Int(pixel[g]), blue = Int(pixel[b])
                // Premultiplied levels: compare luma at full coverage.
                var luma = (54 * red + 183 * green + 19 * blue + 128) >> 8
                if alpha < 255 { luma = min(255, luma * 255 / alpha) }
                let amount = weight * table[luma] * Float(alpha) / 255
                guard amount >= 0.5 else { continue }
                let level = Int(amount.rounded())
                pixel[r] = UInt8(max(0, red - level))
                pixel[g] = UInt8(max(0, green - level))
                pixel[b] = UInt8(max(0, blue - level))
            }
        }
    }

    /// Estimates `strength` from pairs of raw wallpaper and real display
    /// pixels at known depths. Returns nil when the samples are too dark or
    /// too few to tell, since the scrim leaves dark pixels unchanged.
    public static func estimateStrength(samples: [ScrimSample], menuBarHeight: CGFloat,
                                        scrimHeight: CGFloat) -> CGFloat? {
        let model = MenuBarScrim(menuBarHeight: menuBarHeight, scrimHeight: scrimHeight)
        var ratios: [CGFloat] = []
        for sample in samples {
            let predicted = model.darkening(luma: luma(red: sample.raw.0, green: sample.raw.1, blue: sample.raw.2),
                                            depth: sample.depth)
            // Below a few levels the ratio is dominated by rounding noise.
            guard predicted >= 6 else { continue }
            let observed = ((sample.raw.0 - sample.display.0) + (sample.raw.1 - sample.display.1) +
                            (sample.raw.2 - sample.display.2)) / 3
            ratios.append(observed / predicted)
        }
        guard ratios.count >= 24 else { return nil }
        ratios.sort()
        // Median: desktop icons or other overlays in the strip are outliers.
        let median = ratios[ratios.count / 2]
        return min(2, max(0, median))
    }
}

public struct ScrimSample: Sendable {
    public var raw: (CGFloat, CGFloat, CGFloat)
    public var display: (CGFloat, CGFloat, CGFloat)
    public var depth: CGFloat
    public init(raw: (CGFloat, CGFloat, CGFloat), display: (CGFloat, CGFloat, CGFloat), depth: CGFloat) {
        self.raw = raw
        self.display = display
        self.depth = depth
    }
}
