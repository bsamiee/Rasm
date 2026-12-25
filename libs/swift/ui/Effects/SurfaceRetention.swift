// --- [TYPES] ---------------------------------------------------------------------------

struct SurfaceRetention: Sendable {
    enum Step: Equatable, Sendable {
        case mount
        case wait(Duration, id: Int)
        case cancelWait
        case releaseDrawables
        case release
    }

    private enum Phase: Equatable, Sendable {
        case empty
        case held
        case leaving
        case rested
    }

    private var phase = Phase.empty
    private var waits = 0

    mutating func update(isShown: Bool, permitsShaders: Bool, hiddenRetention: Duration?) -> [Step] {
        switch (phase, permitsShaders, isShown, hiddenRetention) {
        case (.empty, true, true, _), (.rested, true, true, _):
            phase = .held
            return [.cancelWait, .mount]
        case (.leaving, true, true, _):
            phase = .held
            return [.cancelWait]
        case (.held, true, false, let rest?):
            (phase, waits) = (.leaving, waits + 1)
            return [.wait(rest, id: waits)]
        case (.held, false, _, _), (.leaving, false, _, _), (.rested, false, _, _):
            phase = .empty
            return [.cancelWait, .release]
        case (.empty, _, _, _), (.held, true, _, _), (.leaving, true, false, _), (.rested, true, false, _): return []
        }
    }

    mutating func clear() { phase = .empty }

    mutating func endWait(_ id: Int, isMemoryShort: Bool) -> [Step] {
        switch (phase, isMemoryShort) {
        case (.leaving, false) where id == waits:
            phase = .rested
            return [.releaseDrawables]
        case (.leaving, true) where id == waits, (.rested, true) where id == waits:
            phase = .empty
            return [.release]
        default: return []
        }
    }
}
