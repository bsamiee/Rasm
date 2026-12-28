// --- [TYPES] ---------------------------------------------------------------------------

enum SurfaceRetention: Equatable, Sendable {
    case empty
    case held
    case leaving(Duration)
    case rested

    func next(isShown: Bool, permitsShaders: Bool, hiddenRetention: Duration?) -> Self {
        switch (self, permitsShaders, isShown, hiddenRetention) {
        case (_, false, _, _): .empty
        case (_, true, true, _), (.leaving, true, false, nil): .held
        case (.held, true, false, let rest?), (.leaving, true, false, let rest?): .leaving(rest)
        case (.empty, true, false, _), (.held, true, false, nil), (.rested, true, false, _): self
        }
    }

    func settled(isMemoryShort: Bool) -> Self {
        switch self {
        case .leaving, .rested: isMemoryShort ? .empty : .rested
        case .empty, .held: self
        }
    }
}
