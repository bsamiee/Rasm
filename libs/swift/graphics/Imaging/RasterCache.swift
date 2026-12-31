internal import Concurrency
internal import Containers
public import CoreGraphics
internal import Encoding
internal import Foundation
public import Host
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class RasterCache<Key: Hashable & Sendable, Raster: Sendable>: MemoryPressureResponder {
    public enum Keeping: Comparable, Sendable {
        case untilWarning
        case untilCritical
        case pinned
    }

    @MemberwiseInit(.public) public struct Limits: Equatable, Sendable {
        public var count: Int? = nil
        public var bytes: Int? = PixelBudget.memory.bytes
        public var unreadFrames: UInt64? = 90
        public var idle: Duration? = .seconds(3)
    }

    private struct Preparation: Hashable, Sendable {
        let key: Key
        var id = UUID()
    }

    private enum Answer: Sendable {
        case held(Raster)
        case awaited(Preparation)
    }

    private struct Run: Sendable {
        let preparation: Preparation
        var keeping: Keeping
        var waiting = 0
    }

    private struct Publication: Sendable {
        let raster: Raster
        let bytes: Int
        var waiting: Int
    }

    private struct Retired: Sendable {
        var rasters: [(key: Key, raster: Raster)] = []
        var runs: [Run] = []
        var publications: [Publication] = []
    }

    private final class Entry {
        let raster: Raster
        let bytes: Int
        var keeping: Keeping
        var frame: UInt64
        var read: Duration

        init(_ raster: Raster, bytes: Int, keeping: Keeping, frame: UInt64, read: Duration) {
            self.raster = raster
            self.bytes = bytes
            self.keeping = keeping
            self.frame = frame
            self.read = read
        }

        func touch(at now: Duration, frame: UInt64, keeping: Keeping?) -> Bool {
            let isPromoted = self.keeping < .pinned && keeping == .pinned
            (read, self.frame, self.keeping) = (now, frame, max(self.keeping, keeping ?? self.keeping))
            return isPromoted
        }
    }

    private struct State {
        var entries: BoundedCache<Key, Entry>
        var runs: [Key: Run] = [:]
        var published: [Preparation: Publication] = [:]
        var frame: UInt64 = 0

        // --- [RESIDENTS]

        mutating func read(_ key: Key, at now: Duration, keeping: Keeping?) -> (raster: Raster?, retired: Retired) {
            let found = entries[key]
            let promoted = found.flatMap { entry in entry.touch(at: now, frame: frame, keeping: keeping) ? entry : nil }
            return (found?.raster, promoted.map { entry in insert(entry, forKey: key) } ?? Retired())
        }

        private mutating func insert(_ entry: Entry, forKey key: Key) -> Retired {
            Retired(rasters: entries.insert(entry, forKey: key).displaced.map { key, entry in (key, entry.raster) })
        }

        mutating func store(_ raster: Raster, for key: Key, bytes: Int, keeping: Keeping, at now: Duration) -> Retired {
            let detached = runs.removeValue(forKey: key)
            let retired = insert(Entry(raster, bytes: bytes, keeping: keeping, frame: frame, read: now), forKey: key)
            return Retired(rasters: retired.rasters, runs: [detached].compactMap(\.self))
        }

        mutating func remove(detaching isDetached: (Run) -> Bool, where isRemoved: (Key, Entry) -> Bool) -> Retired {
            let detached = runs.values.filter(isDetached)
            detached.forEach { run in runs[run.preparation.key] = nil }
            return Retired(rasters: entries.removeAll(where: isRemoved).map { key, entry in (key, entry.raster) }, runs: detached)
        }

        // --- [PREPARATIONS]

        mutating func request(_ key: Key, at now: Duration, keeping: Keeping) -> (answer: Answer, retired: Retired) {
            switch read(key, at: now, keeping: keeping) {
            case (let raster?, let retired): return (.held(raster), retired)
            case (nil, let retired):
                var run = runs[key] ?? Run(preparation: Preparation(key: key), keeping: keeping)
                (run.keeping, run.waiting) = (max(run.keeping, keeping), run.waiting + 1)
                runs[key] = run
                return (.awaited(run.preparation), retired)
            }
        }

        func accepted(for preparation: Preparation) throws(RenderingError) -> (raster: Raster, bytes: Int)? {
            let answer = published[preparation]
            try RenderingError.require(answer != nil || runs[preparation.key]?.preparation == preparation, .cancelled)
            return answer.map { answer in (answer.raster, answer.bytes) }
        }

        mutating func publish(_ made: (raster: Raster, bytes: Int), for preparation: Preparation, at now: Duration) -> (raster: Raster, retired: Retired) {
            switch (published[preparation], runs[preparation.key]) {
            case (let answer?, _): return (answer.raster, Retired())
            case (nil, let run?) where run.preparation == preparation:
                published[preparation] = Publication(raster: made.raster, bytes: made.bytes, waiting: run.waiting)
                return (made.raster, store(made.raster, for: preparation.key, bytes: made.bytes, keeping: run.keeping, at: now))
            case (nil, _): return (made.raster, Retired())
            }
        }

        mutating func leave(_ preparation: Preparation) -> Retired {
            switch (published[preparation], runs[preparation.key]) {
            case (var answer?, _):
                answer.waiting -= 1
                published[preparation] = answer.waiting == 0 ? nil : answer
                return Retired(publications: [answer])
            case (nil, var run?) where run.preparation == preparation:
                run.waiting -= 1
                runs[preparation.key] = run.waiting == 0 ? nil : run
                return Retired(runs: [run])
            case (nil, _): return Retired()
            }
        }
    }

    public let limits: Limits
    public let pressure = PressureSubscription()
    private let bytes: @Sendable (Raster) -> Int
    private let elapsed: @Sendable () -> Duration
    private let state: Mutex<State>
    private let preparations = SharedTasks<Preparation, (raster: Raster, bytes: Int), RenderingError>()

    public convenience init<C: Clock<Duration>>(_ limits: Limits = Limits(), clock: C = ContinuousClock(), bytes: @escaping @Sendable (Raster) -> Int) {
        self.init(unobserved: limits, clock: clock, bytes: bytes)
        observeSystemPressure()
    }

    init<C: Clock<Duration>>(unobserved limits: Limits, clock: C, bytes: @escaping @Sendable (Raster) -> Int) {
        let start = clock.now
        (self.limits, self.bytes) = (limits, bytes)
        elapsed = { start.duration(to: clock.now) }
        state = Mutex(State(entries: BoundedCache(capacity: limits.count, costLimit: limits.bytes) { _, entry in (entry.bytes, entry.keeping == .pinned) }))
    }

    public var count: Int { state.withLock { held in held.entries.count } }

    // --- [LOOKUPS]

    public subscript(key: Key) -> Raster? {
        let now = elapsed()
        return state.withLock { held in held.read(key, at: now, keeping: nil) }.raster
    }

    public func prepare(_ key: Key, keeping: Keeping = .untilCritical, _ make: @escaping @Sendable () async throws(RenderingError) -> Raster) async throws(RenderingError) -> Raster {
        try RenderingError.checkCancellation()
        let requested = elapsed()
        switch state.withLock({ held in held.request(key, at: requested, keeping: keeping) }).answer {
        case .held(let raster): return raster
        case .awaited(let preparation):
            defer { _ = state.withLock { held in held.leave(preparation) } }
            let made = try await preparations.value(for: preparation) { () async throws(RenderingError) in
                switch try self.state.withLock({ held throws(RenderingError) in try held.accepted(for: preparation) }) {
                case let accepted?: return accepted
                case nil:
                    let raster = try await make()
                    return (raster, self.bytes(raster))
                }
            }
            try RenderingError.checkCancellation()
            let completed = elapsed()
            return state.withLock { held in held.publish(made, for: preparation, at: completed) }.raster
        }
    }

    public func store(_ raster: Raster, for key: Key, keeping: Keeping = .untilCritical) {
        let (now, bytes) = (elapsed(), bytes(raster))
        _ = state.withLock { held in held.store(raster, for: key, bytes: bytes, keeping: keeping, at: now) }
    }

    // --- [EVICTION]

    @discardableResult public func advanceFrame() -> Int {
        state.withLock { held in held.frame &+= 1 }
        return removeExpired()
    }

    @discardableResult public func removeExpired() -> Int {
        let now = elapsed()
        return state.withLock { [limits] held in
            let frame = held.frame
            return held.remove(detaching: { _ in false }) { _, entry in
                let isUnread: Bool = limits.unreadFrames.map { frames in frame &- entry.frame >= frames } ?? false
                let isIdle: Bool = limits.idle.map { idle in now - entry.read >= idle } ?? false
                return entry.keeping < .pinned && (isUnread || isIdle)
            }
        }.rasters.count
    }

    @discardableResult public func remove(where isRemoved: @Sendable (Key) -> Bool) -> Int {
        state.withLock { held in held.remove(detaching: { run in isRemoved(run.preparation.key) }) { key, _ in isRemoved(key) } }.rasters.count
    }

    @discardableResult public func applyMemoryPressure(_ level: MemoryPressure) -> Int {
        func isReleased(_ keeping: Keeping) -> Bool {
            switch level {
            case .normal: false
            case .warning: keeping == .untilWarning
            case .critical: keeping < .pinned
            }
        }
        return state.withLock { held in held.remove(detaching: { run in isReleased(run.keeping) }) { _, entry in isReleased(entry.keeping) } }.rasters.count
    }
}

extension RasterCache where Raster == CGImage {
    public convenience init<C: Clock<Duration>>(_ limits: Limits = Limits(), clock: C = ContinuousClock()) { self.init(limits, clock: clock) { image in Int(clamping: Int128(image.bytesPerRow) * Int128(image.height)) } }
}

extension RasterCache where Raster == any MTLTexture {
    public convenience init<C: Clock<Duration>>(_ limits: Limits = Limits(), clock: C = ContinuousClock()) {
        self.init(limits, clock: clock) { texture in texture.residentByteCount }
    }
}
