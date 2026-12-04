import XCTest
@testable import TrayCore

final class MenuBarShadeTests: XCTestCase {
    private func row(_ colors: [(UInt8, UInt8, UInt8)]) -> [UInt8] {
        colors.flatMap { [$0.0, $0.1, $0.2, 255] }
    }

    private func factors(shown: [UInt8], raw: [UInt8], radius: Int = 0) -> [Float] {
        shown.withUnsafeBufferPointer { s in
            raw.withUnsafeBufferPointer { r in
                MenuBarShade.factors(shown: s.baseAddress!, raw: r.baseAddress!, width: shown.count / 4,
                                     rows: 1, bytesPerRow: shown.count, radius: radius)
            }
        }
    }

    func testShadowRatioIsMeasuredPerColumn() {
        let raw = row([(100, 120, 160), (100, 120, 160)])
        let shown = row([(80, 96, 128), (100, 120, 160)])
        let result = factors(shown: shown, raw: raw)
        XCTAssertEqual(result[0], 0.8, accuracy: 0.01)
        XCTAssertEqual(result[1], 1, accuracy: 0.001)
        XCTAssertFalse(MenuBarShade.isNeutral(result))
    }

    func testSmoothingAveragesNeighbours() {
        let raw = row(Array(repeating: (100, 100, 100), count: 3))
        let shown = row([(80, 80, 80), (100, 100, 100), (100, 100, 100)])
        let result = factors(shown: shown, raw: raw, radius: 1)
        XCTAssertEqual(result[1], 280 / 300, accuracy: 0.01)
    }

    func testTooDarkColumnsAndOutliersStayBounded() {
        let raw = row([(1, 1, 1), (100, 100, 100)])
        let shown = row([(0, 0, 0), (255, 255, 255)])
        let result = factors(shown: shown, raw: raw)
        XCTAssertEqual(result[0], 1)
        XCTAssertEqual(result[1], 1.3, accuracy: 0.001)
    }

    func testApplyMultipliesOnlyTheGivenRows() {
        var pixels = row([(100, 50, 200)]) + row([(100, 50, 200)])
        pixels.withUnsafeMutableBufferPointer {
            MenuBarShade.apply([0.5], to: $0.baseAddress!, width: 1, rows: 1..<2, bytesPerRow: 4)
        }
        XCTAssertEqual(Array(pixels[0..<4]), [100, 50, 200, 255])
        XCTAssertEqual(Array(pixels[4..<8]), [50, 25, 100, 255])
    }
}
