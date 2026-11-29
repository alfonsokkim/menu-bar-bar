import CoreGraphics
import Foundation

/// Follows the popup of a bundled item that was temporarily moved into the
/// visible menu bar, so it can return to the bundle once its menu closes.
public struct BorrowedPopupLifecycle: Sendable {
    public enum State: Equatable, Sendable {
        /// Pressed, no popup yet.
        case waiting
        /// At least one popup window is on screen.
        case open
        /// Popups appeared and have now been gone for the grace period.
        case closed
        /// Nothing appeared in time, such as an app that opens a regular
        /// window or ignores the press.
        case neverOpened
    }

    public let openTimeout: TimeInterval
    public let closeGrace: TimeInterval
    private var start: TimeInterval?
    private var seenOpen = false
    private var emptySince: TimeInterval?

    public init(openTimeout: TimeInterval = 1.5, closeGrace: TimeInterval = 0.25) {
        self.openTimeout = openTimeout
        self.closeGrace = closeGrace
    }

    /// Feed the number of the app's new popup windows currently on screen.
    public mutating func observe(popups: Int, at time: TimeInterval) -> State {
        if start == nil { start = time }
        if popups > 0 {
            seenOpen = true
            emptySince = nil
            return .open
        }
        guard seenOpen else {
            return time - (start ?? time) >= openTimeout ? .neverOpened : .waiting
        }
        // Menus can briefly swap windows, such as when a submenu replaces
        // its parent. Require a short quiet period before returning the item.
        if emptySince == nil { emptySince = time }
        return time - (emptySince ?? time) >= closeGrace ? .closed : .open
    }
}

public enum BorrowedItemPlacement {
    /// Items between `id` and the divider in its native row. Returning the
    /// item that far left of the divider restores its slot in the bundle.
    public static func itemsRight(of id: UInt32, divider: UInt32, in row: [(id: UInt32, frame: CGRect)]) -> [UInt32] {
        guard let item = row.first(where: { $0.id == id })?.frame,
              let end = row.first(where: { $0.id == divider })?.frame else { return [] }
        return row.filter {
            $0.id != id && $0.id != divider && abs($0.frame.midY - item.midY) < 3 &&
            $0.frame.minX >= item.maxX - 1 && $0.frame.maxX <= end.minX + 1
        }.sorted { $0.frame.minX < $1.frame.minX }.map(\.id)
    }

    /// Current width of those items that are still bundled, left of the divider.
    public static func gap(for ids: [UInt32], divider: CGRect, in row: [(id: UInt32, frame: CGRect)]) -> CGFloat {
        row.filter { ids.contains($0.id) && abs($0.frame.midY - divider.midY) < 3 && $0.frame.maxX <= divider.minX + 1 }
            .reduce(0) { $0 + $1.frame.width }
    }

    /// AXPress results that mean the press reached the app. Apps that run a
    /// menu modally from their press handler report "cannot complete" when
    /// the messaging timeout expires, while their menu is open.
    public static func pressWasDelivered(_ result: Int32) -> Bool {
        result == 0 /* success */ || result == -25204 /* cannotComplete */
    }
}
