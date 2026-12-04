import AppKit
import SwiftUI
import TrayCore
import os

struct WallpaperSnapshot {
    let image: CGImage
    let frame: CGRect
}

enum WallpaperBackdrop {
    private typealias Capture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
    private static let capture: Capture? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil }
        return unsafeBitCast(symbol, to: Capture.self)
    }()

    /// Fullscreen spaces use the Dock's backdrop instead of desktop wallpaper.
    /// Desktop icons, menu material and application windows stay excluded.
    static func windowID(in windows: [[String: Any]], display: CGRect) -> CGWindowID? {
        let desktop = Int(CGWindowLevelForKey(.desktopWindow))
        let candidates = windows.filter { info in
            guard (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds) else { return false }
            return frame.contains(display)
        }
        let fullscreen = candidates.first {
            ($0[kCGWindowLayer as String] as? Int) == desktop + 1 &&
            ($0[kCGWindowOwnerName as String] as? String) == "Dock" &&
            ($0[kCGWindowName as String] as? String) == "Fullscreen Backdrop"
        }
        let wallpaper = candidates.first {
            guard let layer = $0[kCGWindowLayer as String] as? Int else { return false }
            return (desktop - 1...desktop).contains(layer)
        }
        return (fullscreen ?? wallpaper)?[kCGWindowNumber as String] as? CGWindowID
    }

    static func quartzFrame(_ frame: CGRect, primaryTop: CGFloat) -> CGRect {
        CGRect(x: frame.minX, y: primaryTop - frame.maxY, width: frame.width, height: frame.height)
    }

    /// `panel` is the shelf's own window while it is on screen, so live
    /// captures of the menu bar can leave it out.
    static func snapshot(for shelf: CGRect, screen: NSScreen, panel: CGWindowID? = nil) -> WallpaperSnapshot? {
        guard let primaryTop = NSScreen.screens.first?.frame.maxY else { return nil }
        let display = quartzFrame(screen.frame, primaryTop: primaryTop)
        let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        guard let id = windowID(in: windows, display: display) else { return nil }
        // A narrow full-width strip covers horizontal shelf resize animations
        // without scaling or moving the wallpaper within the shape.
        let frame = CGRect(x: screen.frame.minX, y: shelf.minY, width: screen.frame.width, height: shelf.height)
        guard let image = capture?(quartzFrame(frame, primaryTop: primaryTop),
                                   CGWindowListOption.optionIncludingWindow.rawValue, id,
                                   CGWindowImageOption.bestResolution.rawValue)?.takeRetainedValue(),
              StatusIconCache.hasVisiblePixels(image) else { return nil }
        let top = screen.frame.maxY - frame.maxY
        let rowHeight = frame.height / CGFloat(image.height)
        // The wallpaper window excludes the menu bar scrim that the compositor
        // draws over it. Recreate that scrim so the shelf matches its edges.
        let scrim = scrim(in: windows, display: display, wallpaper: id)
        var result = image
        if let scrim, let scrimmed = applying(scrim, to: result, top: top, rowHeight: rowHeight) {
            result = scrimmed
        }
        if let shaded = matchingMenuBarShade(result, top: top, rowHeight: rowHeight, display: display,
                                             windows: windows, wallpaper: id, scrim: scrim, panel: panel) {
            result = shaded
        }
        return WallpaperSnapshot(image: result, frame: frame)
    }

    // MARK: Window shadows in the menu bar

    /// Windows touching the menu bar cast shadows up into its lower rows,
    /// which the wallpaper capture lacks. Use the displayed pixels for the
    /// part of the shelf inside the menu bar, and carry the shade of the bar's
    /// last row down through the body, so the seam and the flared corners
    /// meet the bar at the same brightness.
    private static func matchingMenuBarShade(_ image: CGImage, top: CGFloat, rowHeight: CGFloat, display: CGRect,
                                             windows: [[String: Any]], wallpaper: CGWindowID,
                                             scrim: MenuBarScrim?, panel: CGWindowID?) -> CGImage? {
        let isWallpaper = windows.contains {
            ($0[kCGWindowNumber as String] as? CGWindowID) == wallpaper &&
            ($0[kCGWindowName as String] as? String) != "Fullscreen Backdrop"
        }
        guard isWallpaper, let capture, rowHeight > 0,
              let bar = MenuBarGeometry.window(in: windows, display: display),
              top >= 0, top <= bar.frame.height else { return nil }
        let barHeight = bar.frame.height
        let below = belowReference(bar: bar.id, panel: panel, windows: windows)
        let options = CGWindowImageOption.bestResolution.rawValue
        let width = image.width
        // Captures shorter than a point return the whole screen, so read a
        // two point strip at the bar's bottom. Its last pixel row holds the
        // dark outline of windows that start under the bar, which the shelf
        // hides; the row above it is the reference.
        let strip: CGFloat = 2
        let stripRows = Int((strip / rowHeight).rounded())
        let edge = CGRect(x: display.minX, y: display.minY + barHeight - strip, width: display.width, height: strip)
        guard stripRows >= 2,
              let shownEdge = capture(edge, CGWindowListOption.optionOnScreenBelowWindow.rawValue, below, options)?
                .takeRetainedValue(),
              let rawEdge = capture(edge, CGWindowListOption.optionIncludingWindow.rawValue, wallpaper, options)?
                .takeRetainedValue(),
              shownEdge.width == width, shownEdge.height == stripRows,
              rawEdge.width == width, rawEdge.height == stripRows,
              let shownPixels = RGBAPixels(shownEdge, width: width, height: stripRows),
              let rawPixels = RGBAPixels(rawEdge, width: width, height: stripRows),
              let pixels = RGBAPixels(image, width: width, height: image.height) else { return nil }
        scrim?.apply(to: rawPixels.data, width: width, height: stripRows, bytesPerRow: rawPixels.bytesPerRow,
                     top: barHeight - strip, rowHeight: rowHeight)
        let reference = stripRows - 2
        let radius = Int((6 / rowHeight).rounded())
        let factors = MenuBarShade.factors(shown: shownPixels.data + reference * shownPixels.bytesPerRow,
                                           raw: rawPixels.data + reference * rawPixels.bytesPerRow, width: width,
                                           rows: 1, bytesPerRow: rawPixels.bytesPerRow, radius: radius)
        let joinRows = min(pixels.height, max(0, Int(((barHeight - top) / rowHeight).rounded())))
        if !MenuBarShade.isNeutral(factors) {
            MenuBarShade.apply(factors, to: pixels.data, width: width, rows: joinRows..<pixels.height,
                               bytesPerRow: pixels.bytesPerRow)
        }
        // Inside the bar, show exactly what the display shows there, minus
        // the outline row, which repeats the reference row instead.
        if joinRows >= 2 {
            let join = CGRect(x: display.minX, y: display.minY + top, width: display.width,
                              height: CGFloat(joinRows) * rowHeight)
            if let shownJoin = capture(join, CGWindowListOption.optionOnScreenBelowWindow.rawValue, below, options)?
                .takeRetainedValue(),
               shownJoin.width == width, shownJoin.height == joinRows,
               let joinPixels = RGBAPixels(shownJoin, width: width, height: joinRows) {
                for row in 0..<joinRows {
                    let source = min(row, joinRows - 2)
                    (pixels.data + row * pixels.bytesPerRow)
                        .update(from: joinPixels.data + source * joinPixels.bytesPerRow, count: width * 4)
                }
            }
        }
        return pixels.context.makeImage()
    }

    /// Captures below this window include everything under the menu bar but
    /// neither the bar's own titles nor the shelf panel, whichever is lower.
    private static func belowReference(bar: CGWindowID, panel: CGWindowID?, windows: [[String: Any]]) -> CGWindowID {
        guard let panel,
              let barIndex = windows.firstIndex(where: { ($0[kCGWindowNumber as String] as? CGWindowID) == bar }),
              let panelIndex = windows.firstIndex(where: { ($0[kCGWindowNumber as String] as? CGWindowID) == panel }),
              panelIndex > barIndex else { return bar }
        return panel
    }

    // MARK: Menu bar scrim

    private struct ScrimEstimate {
        let wallpaper: CGWindowID
        let strength: CGFloat?
        let time: TimeInterval
    }
    private static var scrimEstimates: [String: ScrimEstimate] = [:]
    private static let scrimLogger = Logger(subsystem: "com.alfonsokim.tray", category: "Scrim")

    /// Forces the next snapshot to measure the scrim again, such as on open.
    static func invalidateScrim() { scrimEstimates = [:] }

    /// The compositor's scrim window for this display, if any.
    static func scrimWindow(in windows: [[String: Any]], display: CGRect) -> CGRect? {
        windows.lazy.compactMap { info -> CGRect? in
            guard (info[kCGWindowOwnerName as String] as? String) == "Window Server",
                  (info[kCGWindowName as String] as? String) == "underbelly",
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds),
                  abs(frame.minX - display.minX) < 2, abs(frame.minY - display.minY) < 2,
                  abs(frame.width - display.width) < 2, frame.height > 0 else { return nil }
            return frame
        }.first
    }

    /// Only desktop wallpaper sits beneath the scrim. Fullscreen backdrops,
    /// hidden menu bars and failed measurements keep the plain capture.
    private static func scrim(in windows: [[String: Any]], display: CGRect, wallpaper: CGWindowID) -> MenuBarScrim? {
        let isWallpaper = windows.contains {
            ($0[kCGWindowNumber as String] as? CGWindowID) == wallpaper &&
            ($0[kCGWindowName as String] as? String) != "Fullscreen Backdrop"
        }
        guard isWallpaper, let underbelly = scrimWindow(in: windows, display: display),
              let bar = MenuBarGeometry.window(in: windows, display: display),
              underbelly.height > bar.frame.height else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        let key = "\(display.minX),\(display.minY),\(display.width),\(display.height)"
        let previous = scrimEstimates[key]
        let strength: CGFloat?
        if let previous, previous.wallpaper == wallpaper, now - previous.time < 6 {
            strength = previous.strength
        } else {
            switch measureStrength(display: display, menuBar: bar, scrimHeight: underbelly.height, wallpaper: wallpaper) {
            case .failed:
                strength = nil
            case .undetermined:
                // A dark strip at the top cannot show the scrim. Keep a prior
                // reading for this display, or trust the calibration.
                strength = previous?.strength ?? 1
            case .measured(let value):
                strength = value >= MenuBarScrim.minimumStrength ? value : nil
            }
            scrimEstimates[key] = ScrimEstimate(wallpaper: wallpaper, strength: strength, time: now)
        }
        guard let strength else { return nil }
        return MenuBarScrim(menuBarHeight: bar.frame.height, scrimHeight: underbelly.height, strength: strength)
    }

    private enum StrengthReading { case failed, undetermined, measured(CGFloat) }

    /// Compares real display pixels with raw wallpaper at the top of the menu
    /// bar. Compositing only windows below the menu bar window leaves out menu
    /// titles and status icons, and app window shadows do not reach this high.
    private static func measureStrength(display: CGRect, menuBar: MenuBarGeometry.Window,
                                        scrimHeight: CGFloat, wallpaper: CGWindowID) -> StrengthReading {
        let top: CGFloat = 1
        let rows = max(2, min(8, (menuBar.frame.height * 0.3).rounded(.down)))
        let rect = CGRect(x: display.minX, y: display.minY + top, width: display.width, height: rows)
        guard let capture,
              let shown = capture(rect, CGWindowListOption.optionOnScreenBelowWindow.rawValue, menuBar.id,
                                  CGWindowImageOption.nominalResolution.rawValue)?.takeRetainedValue(),
              let raw = capture(rect, CGWindowListOption.optionIncludingWindow.rawValue, wallpaper,
                                CGWindowImageOption.nominalResolution.rawValue)?.takeRetainedValue(),
              let shownPixels = RGBAPixels(shown, width: Int(rect.width), height: Int(rows)),
              let rawPixels = RGBAPixels(raw, width: Int(rect.width), height: Int(rows)) else { return .failed }
        var samples: [ScrimSample] = []
        samples.reserveCapacity(rawPixels.width * rawPixels.height / 2)
        for row in 0..<rawPixels.height {
            let depth = top + (CGFloat(row) + 0.5) * rows / CGFloat(rawPixels.height)
            for column in stride(from: 0, to: rawPixels.width, by: 2) {
                let a = rawPixels.color(column, row), b = shownPixels.color(column, row)
                guard a.3 == 255, b.3 == 255 else { continue }
                samples.append(ScrimSample(raw: (a.0, a.1, a.2), display: (b.0, b.1, b.2), depth: depth))
            }
        }
        guard let strength = MenuBarScrim.estimateStrength(samples: samples, menuBarHeight: menuBar.frame.height,
                                                           scrimHeight: scrimHeight) else {
            scrimLogger.debug("Scrim strength undetermined from \(samples.count) samples")
            return .undetermined
        }
        scrimLogger.notice("Scrim strength \(Double(strength), format: .fixed(precision: 2)) from \(samples.count) samples")
        return .measured(strength)
    }

    private static func applying(_ scrim: MenuBarScrim, to image: CGImage, top: CGFloat, rowHeight: CGFloat) -> CGImage? {
        guard let pixels = RGBAPixels(image, width: image.width, height: image.height) else { return nil }
        scrim.apply(to: pixels.data, width: pixels.width, height: pixels.height, bytesPerRow: pixels.bytesPerRow,
                    top: top, rowHeight: rowHeight)
        return pixels.context.makeImage()
    }
}

/// Premultiplied 8-bit Display P3 pixels, the space the scrim was measured in.
private struct RGBAPixels {
    let context: CGContext
    let data: UnsafeMutablePointer<UInt8>
    let width: Int
    let height: Int
    var bytesPerRow: Int { context.bytesPerRow }

    init?(_ image: CGImage, width: Int, height: Int) {
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.displayP3),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue |
                                        CGBitmapInfo.byteOrder32Big.rawValue),
              let data = context.data else { return nil }
        context.interpolationQuality = .none
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        self.context = context
        self.data = data.assumingMemoryBound(to: UInt8.self)
        self.width = width
        self.height = height
    }

    func color(_ x: Int, _ y: Int) -> (CGFloat, CGFloat, CGFloat, UInt8) {
        let pixel = data + y * bytesPerRow + x * 4
        return (CGFloat(pixel[0]), CGFloat(pixel[1]), CGFloat(pixel[2]), pixel[3])
    }
}

struct WallpaperSurface: NSViewRepresentable {
    let snapshot: WallpaperSnapshot?
    var joinHeight: CGFloat = 0

    func makeNSView(context: Context) -> WallpaperSurfaceView { WallpaperSurfaceView() }
    func updateNSView(_ view: WallpaperSurfaceView, context: Context) {
        guard view.snapshot?.image !== snapshot?.image || view.snapshot?.frame != snapshot?.frame ||
              view.joinHeight != joinHeight else { return }
        view.snapshot = snapshot
        view.joinHeight = joinHeight
        view.needsDisplay = true
    }
}

final class WallpaperSurfaceView: NSView {
    var snapshot: WallpaperSnapshot?
    var joinHeight: CGFloat = 0
    private struct JoinMask {
        let size: CGSize
        let joinHeight: CGFloat
        let scale: CGFloat
        let image: CGImage
    }
    private var joinMask: JoinMask?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func layout() {
        super.layout()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        // If capture is unavailable, keep applications behind the shelf hidden.
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        if let snapshot, let window {
            let location = window.convertToScreen(convert(bounds, to: nil))
            let destination = snapshot.frame.offsetBy(dx: -location.minX, dy: -location.minY)
            context.interpolationQuality = .none
            context.draw(snapshot.image, in: destination)
        }
        // Fade only the part above the shelf body. The body keeps the exact
        // wallpaper pixels, while native status windows remain above this panel.
        guard joinHeight > 0 else { return }
        let scale = max(1, hypot(context.ctm.c, context.ctm.d))
        guard let mask = opacityMask(scale: scale) else {
            context.clear(CGRect(x: bounds.minX, y: bounds.maxY - joinHeight,
                                 width: bounds.width, height: joinHeight))
            return
        }
        context.saveGState()
        context.setBlendMode(.destinationIn)
        context.interpolationQuality = .none
        context.draw(mask, in: bounds)
        context.restoreGState()
    }

    private func opacityMask(scale: CGFloat) -> CGImage? {
        if let joinMask, joinMask.size == bounds.size,
           joinMask.joinHeight == joinHeight, joinMask.scale == scale { return joinMask.image }
        let width = Int(ceil(bounds.width * scale))
        let height = Int(ceil(bounds.height * scale))
        guard width > 0, height > 0,
              let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let pixels = bitmap.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        pixels.initialize(repeating: 255, count: bitmap.bytesPerRow * height)
        for y in 0..<min(height, Int(ceil(joinHeight * scale))) {
            for x in 0..<width {
                let point = CGPoint(x: (CGFloat(x) + 0.5) / scale, y: (CGFloat(y) + 0.5) / scale)
                let alpha = ShelfSurface.joinOpacity(at: point, width: bounds.width, joinHeight: joinHeight)
                let value = UInt8((alpha * 255).rounded())
                let offset = y * bitmap.bytesPerRow + x * 4
                for channel in 0..<4 { pixels[offset + channel] = value }
            }
        }
        guard let image = bitmap.makeImage() else { return nil }
        joinMask = JoinMask(size: bounds.size, joinHeight: joinHeight, scale: scale, image: image)
        return image
    }
}
