import Foundation

/// One status item on the menu bar row that holds the divider.
public struct StatusItemSighting: Equatable, Sendable {
    /// Stable identity, as `ShelfOrder.identity(bundle:title:occurrence:)`.
    public let key: String
    public let windowID: UInt32
    /// Left of the divider, so hidden in the bundle.
    public let isBundled: Bool
    /// The app stores a macOS preferred position for this item, so it was
    /// placed before, by the user or by a previous reveal.
    public let hasSavedPosition: Bool

    public init(key: String, windowID: UInt32, isBundled: Bool, hasSavedPosition: Bool) {
        self.key = key
        self.windowID = windowID
        self.isBundled = isBundled
        self.hasSavedPosition = hasSavedPosition
    }
}

/// Finds status items that are new to the user. macOS adds a new item at the
/// left end of the menu bar, which is inside the hidden bundle, so a newly
/// launched app's icon would vanish without the user ever seeing it.
///
/// Every item seen is remembered. An item never seen before that appears in
/// the bundle without a saved position is new and should be revealed. Items
/// that were already there when tracking began are left where they are.
public struct NewStatusItemTracker: Sendable {
    /// Scans that only learn the current items when tracking first begins,
    /// so one slow app answering late is not mistaken for a new one.
    public static let seedScans = 3
    /// A new item must still be in the bundle this long after it is first
    /// seen, while its app finishes creating it.
    public static let confirmDelay: TimeInterval = 0.4
    public static let capacity = 1000

    public private(set) var known: [String]
    /// Set whenever `known` changes, until `didSave()`.
    public private(set) var needsSave = false
    public private(set) var seedScansRemaining: Int
    private var knownSet: Set<String>
    private var pending: [String: (windowID: UInt32, since: TimeInterval)] = [:]

    /// `known` is nil before the first run, which then learns every current
    /// item. `alsoKnown` adds items the user bundled earlier that may not be
    /// running right now.
    public init(known: [String]?, alsoKnown: [String] = []) {
        var keys: [String] = []
        var set = Set<String>()
        for key in (known ?? []) + alsoKnown where !key.isEmpty && set.insert(key).inserted {
            keys.append(key)
        }
        self.known = keys
        self.knownSet = set
        self.seedScansRemaining = known == nil ? Self.seedScans : 0
        if keys.count != (known ?? []).count { needsSave = true }
    }

    public var isSeeding: Bool { seedScansRemaining > 0 }

    public func isKnown(_ key: String) -> Bool { knownSet.contains(key) }

    /// Records a scan and returns the new bundled items ready to reveal. A
    /// returned item stays pending, and is returned again by later scans,
    /// until it is marked known or leaves the bundle.
    public mutating func observe(_ sightings: [StatusItemSighting], at time: TimeInterval) -> [StatusItemSighting] {
        if isSeeding {
            // An empty scan says nothing about what exists. Do not count it.
            guard !sightings.isEmpty else { return [] }
            sightings.forEach { markKnown($0.key) }
            seedScansRemaining -= 1
            if !isSeeding { needsSave = true }
            return []
        }
        var ready: [StatusItemSighting] = []
        var seen = Set<String>()
        for sighting in sightings where seen.insert(sighting.key).inserted {
            guard !isKnown(sighting.key) else { continue }
            // Visible items, and items placed in the bundle on purpose, are
            // where the user expects them.
            guard sighting.isBundled, !sighting.hasSavedPosition else {
                markKnown(sighting.key)
                continue
            }
            if let entry = pending[sighting.key], entry.windowID == sighting.windowID {
                if time - entry.since >= Self.confirmDelay { ready.append(sighting) }
            } else {
                pending[sighting.key] = (sighting.windowID, time)
            }
        }
        // An app that quit before its item was revealed is new again later.
        pending = pending.filter { seen.contains($0.key) && !isKnown($0.key) }
        return ready
    }

    public mutating func markKnown(_ key: String) {
        pending[key] = nil
        guard !key.isEmpty, knownSet.insert(key).inserted else { return }
        known.append(key)
        if known.count > Self.capacity {
            let dropped = known.prefix(known.count - Self.capacity)
            dropped.forEach { knownSet.remove($0) }
            known.removeFirst(dropped.count)
        }
        needsSave = true
    }

    public mutating func didSave() { needsSave = false }
}
