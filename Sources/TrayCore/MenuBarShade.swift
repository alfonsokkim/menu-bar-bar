import Foundation

/// Windows that start at the menu bar's bottom edge cast their shadows up
/// into the translucent menu bar, darkening its lower rows. The shelf shows
/// unshadowed wallpaper, so without this its top edge looks brighter than the
/// bar it hangs from.
///
/// The shade is measured per column just above the bar's bottom edge (below
/// it lies the outline of windows under the bar), as the ratio of
/// what the display shows there to the wallpaper (with the scrim applied), and
/// carried down through the shelf so both sides of the seam match.
public enum MenuBarShade {
    /// Ratios outside this range come from overlays, not shadows.
    static let range: ClosedRange<Float> = 0.3...1.3
    /// Raw luma below this is too dark to measure a ratio from.
    static let minimumLuma: Float = 4

    /// One factor per column. `shown` and `raw` are premultiplied 8-bit RGBA
    /// rows of the same width; columns are smoothed over `radius` pixels.
    public static func factors(shown: UnsafePointer<UInt8>, raw: UnsafePointer<UInt8>, width: Int,
                               rows: Int, bytesPerRow: Int, radius: Int) -> [Float] {
        guard width > 0, rows > 0 else { return [] }
        var shownLuma = [Float](repeating: 0, count: width)
        var rawLuma = [Float](repeating: 0, count: width)
        for row in 0..<rows {
            let s = shown + row * bytesPerRow, r = raw + row * bytesPerRow
            for column in 0..<width {
                let offset = column * 4
                guard s[offset + 3] == 255, r[offset + 3] == 255 else { continue }
                shownLuma[column] += luma(s + offset)
                rawLuma[column] += luma(r + offset)
            }
        }
        // Box filter over the sums, so dark columns weigh less than bright ones.
        let reach = max(0, radius)
        var factors = [Float](repeating: 1, count: width)
        var shownWindow: Float = 0, rawWindow: Float = 0
        for column in 0..<min(width, reach) {
            shownWindow += shownLuma[column]
            rawWindow += rawLuma[column]
        }
        for column in 0..<width {
            let entering = column + reach
            if entering < width {
                shownWindow += shownLuma[entering]
                rawWindow += rawLuma[entering]
            }
            let leaving = column - reach - 1
            if leaving >= 0 {
                shownWindow -= shownLuma[leaving]
                rawWindow -= rawLuma[leaving]
            }
            let span = Float(min(width - 1, column + reach) - max(0, column - reach) + 1)
            guard rawWindow / (span * Float(rows)) >= minimumLuma else { continue }
            factors[column] = min(range.upperBound, max(range.lowerBound, shownWindow / rawWindow))
        }
        return factors
    }

    /// True when every factor is close enough to 1 to leave pixels alone.
    public static func isNeutral(_ factors: [Float]) -> Bool {
        factors.allSatisfy { abs($0 - 1) < 0.004 }
    }

    /// Multiplies each column of premultiplied RGBA rows by its factor.
    public static func apply(_ factors: [Float], to pixels: UnsafeMutablePointer<UInt8>, width: Int,
                             rows: Range<Int>, bytesPerRow: Int) {
        let columns = min(width, factors.count)
        for row in rows {
            let line = pixels + row * bytesPerRow
            for column in 0..<columns {
                let factor = factors[column]
                guard factor != 1 else { continue }
                let pixel = line + column * 4
                let alpha = Float(pixel[3])
                for channel in 0..<3 {
                    pixel[channel] = UInt8(min(alpha, (Float(pixel[channel]) * factor).rounded()))
                }
            }
        }
    }

    private static func luma(_ pixel: UnsafePointer<UInt8>) -> Float {
        0.2126 * Float(pixel[0]) + 0.7152 * Float(pixel[1]) + 0.0722 * Float(pixel[2])
    }
}
