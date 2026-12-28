internal import Concurrency
internal import Containers
public import CoreGraphics
internal import Foundation
public import Host
internal import IOSurface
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

    private struct Run {
        let preparation: Preparation
        var keeping: Keeping
        var waiting = 0
    }

    private struct Entry: Sendable {
        let raster: Raster
        let bytes: Int
        var keeping: Keeping
        var frame: UInt64
        var read: Duration
    }

    private struct State {
        var entries: BoundedCache<Key, Entry>
        var runs: [Key: Run] = [:]
        var frame: UInt64 = 0

        mutating func read(_ key: Key, at now: Duration, keeping: Keeping?) -> Raster? {
            entries.peek(key).map { entry in
                insert(entry.raster, for: key, bytes: entry.bytes, keeping: max(entry.keeping, keeping ?? entry.keeping), at: now)
                return entry.raster
            }
        }

        mutating func insert(_ raster: Raster, for key: Key, bytes: Int, keeping: Keeping, at now: Duration) {
            entries[key] = Entry(raster: raster, bytes: bytes, keeping: keeping, frame: frame, read: now)
        }

        mutating func join(_ key: Key, keeping: Keeping) -> Preparation {
            var run = runs[key] ?? Run(preparation: Preparation(key: key), keeping: keeping)
            (run.keeping, run.waiting) = (max(run.keeping, keeping), run.waiting + 1)
            runs[key] = run
            return run.preparation
        }

        mutating func leave(_ preparation: Preparation) {
            switch runs[preparation.key] {
            case var run? where run.preparation == preparation:
                run.waiting -= 1
                runs[preparation.key] = run.waiting == 0 ? nil : run
            default: ()
            }
        }

        mutating func remove(where isRemoved: (Key, Entry) -> Bool) -> Int { entries.removeAll(where: isRemoved).count }
    }

    public let limits: Limits
    public let pressure = PressureSubscription()
    private let bytes: @Sendable (Raster) -> Int
    private let elapsed: @Sendable () -> Duration
    private let state: Mutex<State>
    private let preparations = SharedTasks<Preparation, Raster, RenderingError>()

    public init<C: Clock<Duration>>(_ limits: Limits = Limits(), clock: C = ContinuousClock(), bytes: @escaping @Sendable (Raster) -> Int) {
        let start = clock.now
        (self.limits, self.bytes) = (limits, bytes)
        elapsed = { start.duration(to: clock.now) }
        state = Mutex(State(entries: BoundedCache(capacity: limits.count, costLimit: limits.bytes) { _, entry in (entry.bytes, entry.keeping == .pinned) }))
        observeSystemPressure()
    }

    public var count: Int { state.withLock { held in held.entries.count } }

    // --- [LOOKUPS]

    public subscript(key: Key) -> Raster? {
        let now = elapsed()
        return state.withLock { held in held.read(key, at: now, keeping: nil) }
    }

    public func prepare(
        _ key: Key, keeping: Keeping = .untilCritical, _ make: @escaping @Sendable () async throws(RenderingError) -> Raster
    ) async throws(RenderingError) -> Raster {
        try RenderingError.checkCancellation()
        let now = elapsed()
        let answer = state.withLock { held -> Answer in
            switch held.read(key, at: now, keeping: keeping) {
            case let raster?: .held(raster)
            case nil: .awaited(held.join(key, keeping: keeping))
            }
        }
        switch answer {
        case .held(let raster): return raster
        case .awaited(let preparation):
            defer { state.withLock { held in held.leave(preparation) } }
            return try await preparations.value(for: preparation) { [self] () async throws(RenderingError) in
                let raster = try await make()
                let (now, bytes) = (elapsed(), bytes(raster))
                state.withLock { held in
                    switch held.runs[key] {
                    case let run? where run.preparation == preparation: held.insert(raster, for: key, bytes: bytes, keeping: run.keeping, at: now)
                    default: ()
                    }
                }
                return raster
            }
        }
    }

    public func store(_ raster: Raster, for key: Key, keeping: Keeping = .untilCritical) {
        let (now, bytes) = (elapsed(), bytes(raster))
        state.withLock { held in held.insert(raster, for: key, bytes: bytes, keeping: keeping, at: now) }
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
            return held.remove { _, entry in
                let isUnread: Bool = limits.unreadFrames.map { frames in frame &- entry.frame >= frames } ?? false
                let isIdle: Bool = limits.idle.map { idle in now - entry.read >= idle } ?? false
                return entry.keeping < .pinned && (isUnread || isIdle)
            }
        }
    }

    @discardableResult public func remove(where isRemoved: (Key) -> Bool) -> Int {
        state.withLock { held in
            held.runs = held.runs.filter { key, _ in !isRemoved(key) }
            return held.remove { key, _ in isRemoved(key) }
        }
    }

    @discardableResult public func applyMemoryPressure(_ level: MemoryPressure) -> Int {
        state.withLock { held in
            held.remove { _, entry in
                switch level {
                case .normal: false
                case .warning: entry.keeping == .untilWarning
                case .critical: entry.keeping < .pinned
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RasterCache where Raster == CGImage {
    public convenience init<C: Clock<Duration>>(_ limits: Limits = Limits(), clock: C = ContinuousClock()) {
        self.init(limits, clock: clock) { image in image.bytesPerRow * image.height }
    }
}

extension RasterCache where Raster == any MTLTexture {
    public convenience init<C: Clock<Duration>>(_ limits: Limits = Limits(), clock: C = ContinuousClock()) {
        self.init(limits, clock: clock) { texture in
            let root = texture.storageRoot as? any MTLResource
            let surface = (root as? any MTLTexture)?.iosurface
            return max(texture.allocatedSize, root?.allocatedSize ?? 0, root?.heap?.allocatedSize ?? 0, surface.map(IOSurfaceGetAllocSize) ?? 0)
        }
    }
}
