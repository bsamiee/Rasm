internal import Concurrency
internal import Containers
public import CoreGraphics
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

    private enum Answer: Sendable {
        case held(Raster, Retired)
        case awaited(Run)
    }

    private struct Run: Sendable {
        let key: Key
        let generation: UInt64
        let made = Deferred<(raster: Raster, bytes: Int), RenderingError>()
        var readers: [Keeping: Int] = [:]

        var keeping: Keeping { readers.keys.max() ?? .untilWarning }
    }

    private struct Retired: Sendable {
        var rasters: [(key: Key, raster: Raster)] = []
        var runs: [Run] = []
    }

    private final class Entry {
        let generation: UInt64
        let raster: Raster
        let bytes: Int
        var keeping: Keeping
        var frame: UInt64
        var read: Duration

        init(_ raster: Raster, generation: UInt64, bytes: Int, keeping: Keeping, frame: UInt64, read: Duration) {
            (self.raster, self.generation, self.bytes, self.keeping, self.frame, self.read) = (raster, generation, bytes, keeping, frame, read)
        }

        func touch(at now: Duration, frame: UInt64, keeping: Keeping) -> Bool {
            let isPromoted = self.keeping < .pinned && keeping == .pinned
            (read, self.frame, self.keeping) = (now, frame, max(self.keeping, keeping))
            return isPromoted
        }
    }

    private struct State {
        var entries: BoundedCache<Key, Entry>
        var runs: [Key: Run] = [:]
        var frame: UInt64 = 0
        var generation: UInt64 = 0

        var candidates: [(Key, UInt64)] { entries.keys.compactMap { key in entries.peek(key).map { entry in (key, entry.generation) } } + runs.values.map { run in (run.key, run.generation) } }

        mutating func nextGeneration() -> UInt64 {
            generation += 1
            return generation
        }

        mutating func read(_ key: Key, at now: Duration, keeping: Keeping = .untilWarning) -> (raster: Raster, retired: Retired)? {
            entries[key].map { entry in
                let promoted = entry.touch(at: now, frame: frame, keeping: keeping)
                return (entry.raster, promoted ? insert(entry, forKey: key) : Retired())
            }
        }

        mutating func store(_ raster: Raster, for key: Key, bytes: Int, keeping: Keeping, at now: Duration, generation: UInt64? = nil) -> Retired {
            let entry = Entry(raster, generation: generation ?? nextGeneration(), bytes: bytes, keeping: keeping, frame: frame, read: now)
            return insert(entry, forKey: key)
        }

        mutating func remove(detaching isDetached: ((Run) -> Bool)? = nil, where isRemoved: (Entry) -> Bool) -> Retired {
            let detached = isDetached.map { predicate in runs.values.filter(predicate) } ?? []
            detached.forEach { run in runs[run.key] = nil }
            return Retired(rasters: entries.removeAll { _, entry in isRemoved(entry) }.map { key, entry in (key, entry.raster) }, runs: detached)
        }

        private mutating func insert(_ entry: Entry, forKey key: Key) -> Retired {
            let detached = runs.removeValue(forKey: key)
            return Retired(rasters: entries.insert(entry, forKey: key).displaced.map { key, entry in (key, entry.raster) }, runs: detached.map { [$0] } ?? [])
        }

        mutating func request(_ key: Key, at now: Duration, keeping: Keeping) -> Answer {
            switch read(key, at: now, keeping: keeping) {
            case (let raster, let retired)?: return .held(raster, retired)
            case nil:
                var run = runs[key] ?? Run(key: key, generation: nextGeneration())
                run.readers[keeping, default: 0] += 1
                runs[key] = run
                return .awaited(run)
            }
        }

        mutating func leave(_ run: Run, keeping: Keeping, with result: Result<(raster: Raster, bytes: Int), RenderingError>, at now: Duration) -> Retired {
            switch (runs[run.key], result) {
            case (let active?, .success(let made)) where active.generation == run.generation:
                return store(made.raster, for: run.key, bytes: made.bytes, keeping: active.keeping, at: now, generation: active.generation)
            case (var active?, .failure) where active.generation == run.generation:
                active.readers[keeping] = active.readers[keeping].flatMap { count in count > 1 ? count - 1 : nil }
                switch active.made.result {
                case .failure?: runs[run.key] = nil
                default: runs[run.key] = active.readers.isEmpty ? nil : active
                }
            default: break
            }
            return Retired()
        }
    }

    public let limits: Limits
    public let pressure = PressureSubscription()
    private let bytes: @Sendable (Raster) -> Int
    private let elapsed: @Sendable () -> Duration
    private let state: Mutex<State>
    private let preparations = SharedTasks<UInt64, (raster: Raster, bytes: Int), RenderingError>()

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

    // --- [LOOKUPS] ---------------------------------------------------------------------

    public subscript(key: Key) -> Raster? {
        let now = elapsed()
        return state.withLock { held in held.read(key, at: now) }?.raster
    }

    public func prepare(_ key: Key, keeping: Keeping = .untilCritical, _ make: @escaping @Sendable () async throws(RenderingError) -> Raster) async throws(RenderingError) -> Raster {
        try RenderingError.checkCancellation()
        let requested = elapsed()
        switch state.withLock({ held in held.request(key, at: requested, keeping: keeping) }) {
        case .held(let raster, let retired):
            extendLifetime(retired)
            return raster
        case .awaited(let run):
            let outcome =
                switch run.made.result {
                case let result?: Optional(result)
                case nil:
                    await preparations.outcome(for: run.generation) { [bytes] () async throws(RenderingError) in
                        switch run.made.result {
                        case let accepted?: return try accepted.get()
                        case nil:
                            let result = await Result(catching: make)
                            try RenderingError.checkCancellation()
                            let measured = result.map { raster in (raster: raster, bytes: bytes(raster)) }
                            return try await (run.made.resolve(with: measured) ? measured : run.made.wait()).get()
                        }
                    }
                }
            let completed = elapsed()
            let answer = (Task.isCancelled ? nil : outcome) ?? .failure(.cancelled)
            extendLifetime(state.withLock { held in held.leave(run, keeping: keeping, with: answer, at: completed) })
            return try answer.get().raster
        }
    }

    public func store(_ raster: Raster, for key: Key, keeping: Keeping = .untilCritical) {
        let (now, bytes) = (elapsed(), bytes(raster))
        extendLifetime(state.withLock { held in held.store(raster, for: key, bytes: bytes, keeping: keeping, at: now) })
    }

    // --- [EVICTION] --------------------------------------------------------------------

    @discardableResult public func advanceFrame() -> Int { removeExpired(advancingBy: 1) }

    @discardableResult public func removeExpired() -> Int { removeExpired(advancingBy: 0) }

    private func removeExpired(advancingBy count: UInt64) -> Int {
        let now = elapsed()
        return state.withLock { [limits] held in
            held.frame &+= count
            let frame = held.frame
            return held.remove { entry in
                let isUnread: Bool = limits.unreadFrames.map { frames in frame &- entry.frame >= frames } ?? false
                let isIdle: Bool = limits.idle.map { idle in now - entry.read >= idle } ?? false
                return entry.keeping < .pinned && (isUnread || isIdle)
            }
        }.rasters.count
    }

    @discardableResult public func remove(where isRemoved: @Sendable (Key) -> Bool) -> Int {
        let candidates = state.withLock { held in held.candidates }
        let selected = Set(candidates.compactMap { key, generation in isRemoved(key) ? generation : nil })
        return selected.isEmpty ? 0 : state.withLock { held in held.remove(detaching: { run in selected.contains(run.generation) }) { entry in selected.contains(entry.generation) } }.rasters.count
    }

    @discardableResult public func applyMemoryPressure(_ level: MemoryPressure) -> Int {
        let threshold: Keeping? =
            switch level {
            case .normal: nil
            case .warning: .untilWarning
            case .critical: .untilCritical
            }
        return threshold.map { threshold in state.withLock { held in held.remove(detaching: { run in run.keeping <= threshold }) { entry in entry.keeping <= threshold } }.rasters.count } ?? 0
    }
}

extension RasterCache where Raster == CGImage {
    public convenience init<C: Clock<Duration>>(_ limits: Limits = Limits(), clock: C = ContinuousClock()) { self.init(limits, clock: clock) { image in image.byteCount } }
}

extension RasterCache where Raster == any MTLTexture {
    public convenience init<C: Clock<Duration>>(_ limits: Limits = Limits(), clock: C = ContinuousClock()) { self.init(limits, clock: clock) { texture in texture.residentByteCount } }
}
