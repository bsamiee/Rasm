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
        case leaving(Duration)
        case rested
    }

    private var phase = Phase.empty
    private var waits = 0

    mutating func update(isShown: Bool, permitsShaders: Bool, hiddenRetention: Duration?) -> [Step] {
        switch (phase, permitsShaders, isShown, hiddenRetention) {
        case (.empty, true, true, _), (.rested, true, true, _):
            phase = .held
            return [.cancelWait, .mount]
        case (.leaving, true, true, _), (.leaving, true, false, nil):
            phase = .held
            return [.cancelWait]
        case (.leaving(let pending), true, false, let rest?) where pending == rest: return []
        case (.held, true, false, let rest?), (.leaving, true, false, let rest?):
            let cancel: [Step] = phase == .held ? [] : [.cancelWait]
            (phase, waits) = (.leaving(rest), waits + 1)
            return cancel + [.wait(rest, id: waits)]
        case (.held, false, _, _), (.leaving, false, _, _), (.rested, false, _, _):
            phase = .empty
            return [.cancelWait, .release]
        case (.empty, _, _, _), (.held, true, _, _), (.rested, true, false, _): return []
        }
    }

    mutating func clear() { phase = .empty }

    mutating func endWait(_ id: Int, isMemoryShort: Bool) -> [Step] {
        switch (phase, isMemoryShort, waits) {
        case (.leaving, false, id):
            phase = .rested
            return [.releaseDrawables]
        case (.leaving, true, id), (.rested, true, id):
            phase = .empty
            return [.release]
        default: return []
        }
    }
}
