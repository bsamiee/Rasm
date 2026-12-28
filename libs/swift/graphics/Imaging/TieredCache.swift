internal import Containers
internal import Host

// --- [TYPES] ---------------------------------------------------------------------------

struct TieredCache<Key: Hashable & Sendable, Value: Sendable> {
    private struct Entry: Sendable {
        let value: Value
        let cost: Int
        var isPinned: Bool
        var lastFrame: UInt64
        var lastRead: Duration
    }

    private let unreadFrames: UInt64
    private let idleDuration: Duration
    private var frame: UInt64 = 0
    private var tiers: [CacheTier: BoundedCache<Key, Entry>]

    init(_ configuration: RasterCache.Configuration) {
        let tier = BoundedCache<Key, Entry>(capacity: configuration.maxEntriesPerTier, costLimit: configuration.maxBytesPerTier) { _, entry in (entry.cost, entry.isPinned) }
        unreadFrames = configuration.unreadFrames
        idleDuration = configuration.idleDuration
        tiers = Dictionary(uniqueKeysWithValues: CacheTier.allCases.map { name in (name, tier) })
    }

    var count: Int { tiers.values.reduce(0) { count, tier in count + tier.count } }

    func count(in tier: CacheTier) -> Int { tiers[tier]?.count ?? 0 }

    // --- [ENTRIES]

    mutating func read(_ key: Key, in tier: CacheTier, at now: Duration, pinning: Bool = false) -> Value? {
        tiers[tier]?.peek(key).map { entry in
            insert(entry.value, for: key, in: tier, cost: entry.cost, isPinned: entry.isPinned || pinning, at: now)
            return entry.value
        }
    }

    mutating func insert(_ value: Value, for key: Key, in tier: CacheTier, cost: Int, isPinned: Bool, at now: Duration) {
        tiers[tier]?[key] = Entry(value: value, cost: cost, isPinned: isPinned, lastFrame: frame, lastRead: now)
    }

    // --- [EVICTION]

    mutating func advanceFrame(at now: Duration) -> Int {
        frame &+= 1
        return removeExpired(at: now)
    }

    mutating func removeExpired(at now: Duration) -> Int {
        let (frame, unreadFrames, idleDuration) = (self.frame, self.unreadFrames, self.idleDuration)
        return remove { _, _, entry in !entry.isPinned && (frame &- entry.lastFrame >= unreadFrames || now - entry.lastRead >= idleDuration) }
    }

    mutating func release(under level: MemoryPressure) -> Int { remove { _, tier, entry in !tier.isKept(under: level, isPinned: entry.isPinned) } }

    @discardableResult mutating func removeAll(where isRemoved: (Key) -> Bool) -> Int { remove { key, _, _ in isRemoved(key) } }

    private mutating func remove(where isRemoved: (Key, CacheTier, Entry) -> Bool) -> Int {
        let before = count
        CacheTier.allCases.forEach { tier in tiers[tier]?.removeAll { key, entry in isRemoved(key, tier, entry) } }
        return before - count
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CacheTier {
    func isKept(under level: MemoryPressure, isPinned: Bool) -> Bool {
        switch level {
        case .critical: isPinned
        case .normal: true
        case .warning: isPinned || (self != .viewportLayer && self != .postCrop)
        }
    }
}
