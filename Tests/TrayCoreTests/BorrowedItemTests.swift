import CoreGraphics
import Testing
@testable import TrayCore

@Test func borrowedItemWaitsForItsMenuToOpenAndClose() {
    var lifecycle = BorrowedPopupLifecycle(openTimeout: 1.5, closeGrace: 0.25)
    #expect(lifecycle.observe(popups: 0, at: 10.0) == .waiting)
    #expect(lifecycle.observe(popups: 0, at: 10.4) == .waiting)
    #expect(lifecycle.observe(popups: 1, at: 10.5) == .open)
    // Open for a long time is fine: the item stays until the menu closes.
    #expect(lifecycle.observe(popups: 1, at: 70) == .open)
    #expect(lifecycle.observe(popups: 0, at: 70.1) == .open)
    #expect(lifecycle.observe(popups: 0, at: 70.4) == .closed)
}

@Test func briefWindowSwapsDoNotEndTheBorrow() {
    var lifecycle = BorrowedPopupLifecycle(openTimeout: 1.5, closeGrace: 0.25)
    _ = lifecycle.observe(popups: 1, at: 0)
    #expect(lifecycle.observe(popups: 0, at: 0.1) == .open)
    #expect(lifecycle.observe(popups: 2, at: 0.2) == .open)
    #expect(lifecycle.observe(popups: 0, at: 0.4) == .open)
    #expect(lifecycle.observe(popups: 0, at: 0.6) == .open)
    #expect(lifecycle.observe(popups: 0, at: 0.7) == .closed)
}

@Test func nothingOpeningReturnsTheItemAfterTheTimeout() {
    var lifecycle = BorrowedPopupLifecycle(openTimeout: 1.5, closeGrace: 0.25)
    #expect(lifecycle.observe(popups: 0, at: 5) == .waiting)
    #expect(lifecycle.observe(popups: 0, at: 6.4) == .waiting)
    #expect(lifecycle.observe(popups: 0, at: 6.5) == .neverOpened)
}

@Test func borrowedItemRemembersTheBundledItemsToItsRight() {
    let row: [(id: UInt32, frame: CGRect)] = [
        (1, CGRect(x: -4096, y: 0, width: 38, height: 39)),
        (2, CGRect(x: -4058, y: 0, width: 80, height: 39)),
        (3, CGRect(x: -3978, y: 0, width: 161, height: 39)),
        (4, CGRect(x: -3817, y: 0, width: 30, height: 39)),
        (5, CGRect(x: -3787, y: 0, width: 38, height: 39)),
        (6, CGRect(x: -3749, y: 0, width: 38, height: 39)),
        (9, CGRect(x: -3711, y: 0, width: 5016, height: 39)),
        // Visible items right of the divider and another display's mirror row.
        (10, CGRect(x: 1305, y: 0, width: 38, height: 39)),
        (20, CGRect(x: -3700, y: -89, width: 38, height: 39)),
    ]
    #expect(BorrowedItemPlacement.itemsRight(of: 3, divider: 9, in: row) == [4, 5, 6])
    #expect(BorrowedItemPlacement.itemsRight(of: 6, divider: 9, in: row) == [])
    #expect(BorrowedItemPlacement.itemsRight(of: 1, divider: 9, in: row) == [2, 3, 4, 5, 6])
    #expect(BorrowedItemPlacement.itemsRight(of: 42, divider: 9, in: row) == [])
}

@Test func returnGapFollowsCurrentWidthsOfStillBundledItems() {
    let divider = CGRect(x: -3749, y: 0, width: 5016, height: 39)
    let row: [(id: UInt32, frame: CGRect)] = [
        (4, CGRect(x: -3855, y: 0, width: 30, height: 39)),
        // A neighbour's width can change while borrowed, such as live text.
        (5, CGRect(x: -3825, y: 0, width: 40, height: 39)),
        // A neighbour that left the bundle no longer counts.
        (6, CGRect(x: 1400, y: 0, width: 38, height: 39)),
        (9, divider),
    ]
    #expect(BorrowedItemPlacement.gap(for: [4, 5, 6], divider: divider, in: row) == 70)
    #expect(BorrowedItemPlacement.gap(for: [], divider: divider, in: row) == 0)
}

@Test func pressTimeoutsCountAsDelivered() {
    #expect(BorrowedItemPlacement.pressWasDelivered(0))
    // kAXErrorCannotComplete: the app is running its menu modally.
    #expect(BorrowedItemPlacement.pressWasDelivered(-25204))
    #expect(!BorrowedItemPlacement.pressWasDelivered(-25202))
    #expect(!BorrowedItemPlacement.pressWasDelivered(-25205))
}
