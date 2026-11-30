import Testing
@testable import TrayCore

private func item(_ key: String, _ id: UInt32, bundled: Bool = true, saved: Bool = false) -> StatusItemSighting {
    StatusItemSighting(key: key, windowID: id, isBundled: bundled, hasSavedPosition: saved)
}

private func seeded(_ known: [String] = []) -> NewStatusItemTracker {
    NewStatusItemTracker(known: known)
}

@Test func firstRunLearnsEverythingAlreadyInTheMenuBar() {
    var tracker = NewStatusItemTracker(known: nil)
    let current = [item("bundled", 1), item("visible", 2, bundled: false)]
    for scan in 0..<NewStatusItemTracker.seedScans {
        #expect(tracker.observe(current, at: Double(scan)).isEmpty)
    }
    #expect(!tracker.isSeeding)
    #expect(tracker.needsSave)
    #expect(tracker.observe(current, at: 10).isEmpty)
    #expect(tracker.observe(current, at: 11).isEmpty)
}

@Test func seedingCoversAnAppThatAnswersLate() {
    var tracker = NewStatusItemTracker(known: nil)
    _ = tracker.observe([item("a", 1)], at: 0)
    // The slow app's item is only reported by a later seed scan.
    _ = tracker.observe([item("a", 1), item("slow", 2)], at: 2)
    _ = tracker.observe([item("a", 1), item("slow", 2)], at: 4)
    #expect(tracker.observe([item("a", 1), item("slow", 2)], at: 6).isEmpty)
    #expect(tracker.observe([item("a", 1), item("slow", 2)], at: 8).isEmpty)
}

@Test func emptyScansDoNotCountTowardsSeeding() {
    var tracker = NewStatusItemTracker(known: nil)
    _ = tracker.observe([], at: 0)
    _ = tracker.observe([], at: 1)
    #expect(tracker.seedScansRemaining == NewStatusItemTracker.seedScans)
}

@Test func previouslyBundledItemsAreKnownBeforeTheirAppRuns() {
    var tracker = NewStatusItemTracker(known: nil, alsoKnown: ["notion"])
    for scan in 0..<NewStatusItemTracker.seedScans { _ = tracker.observe([item("a", 1)], at: Double(scan)) }
    #expect(tracker.observe([item("a", 1), item("notion", 2)], at: 10).isEmpty)
    #expect(tracker.observe([item("a", 1), item("notion", 2)], at: 11).isEmpty)
}

@Test func newBundledItemIsReadyOnceConfirmed() {
    var tracker = seeded(["a"])
    #expect(tracker.observe([item("a", 1), item("new", 9)], at: 100).isEmpty)
    // Still settling.
    #expect(tracker.observe([item("a", 1), item("new", 9)], at: 100.2).isEmpty)
    let ready = tracker.observe([item("a", 1), item("new", 9)], at: 100.5)
    #expect(ready == [item("new", 9)])
    // It stays ready while the reveal is pending or deferred.
    #expect(tracker.observe([item("a", 1), item("new", 9)], at: 103) == [item("new", 9)])
    tracker.markKnown("new")
    #expect(tracker.observe([item("a", 1), item("new", 9)], at: 104).isEmpty)
    #expect(tracker.known == ["a", "new"])
}

@Test func newVisibleItemIsLearnedWithoutMoving() {
    var tracker = seeded()
    #expect(tracker.observe([item("shown", 3, bundled: false)], at: 0).isEmpty)
    #expect(tracker.isKnown("shown"))
    // Bundling it later is the user's choice.
    #expect(tracker.observe([item("shown", 3)], at: 5).isEmpty)
}

@Test func itemWithSavedPositionIsWhereTheUserPutIt() {
    var tracker = seeded()
    #expect(tracker.observe([item("restored", 4, saved: true)], at: 0).isEmpty)
    #expect(tracker.observe([item("restored", 4, saved: true)], at: 1).isEmpty)
    #expect(tracker.isKnown("restored"))
}

@Test func appQuittingBeforeTheRevealStaysNew() {
    var tracker = seeded()
    _ = tracker.observe([item("new", 5)], at: 0)
    #expect(tracker.observe([], at: 1).isEmpty)
    #expect(!tracker.isKnown("new"))
    // Relaunched with a new window: the confirmation delay starts again.
    #expect(tracker.observe([item("new", 6)], at: 2).isEmpty)
    #expect(tracker.observe([item("new", 6)], at: 2.5) == [item("new", 6)])
}

@Test func recreatedWindowRestartsTheConfirmation() {
    var tracker = seeded()
    _ = tracker.observe([item("new", 5)], at: 0)
    #expect(tracker.observe([item("new", 7)], at: 1).isEmpty)
    #expect(tracker.observe([item("new", 7)], at: 1.5) == [item("new", 7)])
}

@Test func severalNewItemsAreBatched() {
    var tracker = seeded(["a"])
    let scan = [item("one", 10), item("two", 11), item("a", 1)]
    _ = tracker.observe(scan, at: 0)
    #expect(tracker.observe(scan, at: 1).map(\.key) == ["one", "two"])
}

@Test func duplicateKeysInOneScanAreReportedOnce() {
    var tracker = seeded()
    let scan = [item("new", 10), item("new", 10)]
    _ = tracker.observe(scan, at: 0)
    #expect(tracker.observe(scan, at: 1).count == 1)
}

@Test func knownItemsPersistAndTrimTheOldest() {
    var tracker = seeded(["a", "a", "b"])
    #expect(tracker.known == ["a", "b"])
    tracker.didSave()
    tracker.markKnown("b")
    #expect(!tracker.needsSave)
    for index in 0..<NewStatusItemTracker.capacity { tracker.markKnown("k\(index)") }
    #expect(tracker.known.count == NewStatusItemTracker.capacity)
    #expect(!tracker.isKnown("a"))
    #expect(tracker.isKnown("k0"))
    #expect(tracker.needsSave)
}
