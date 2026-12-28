internal import Algorithms
public import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class ClipPlayer: Sendable {
    private struct Wanted: Sendable {
        let source: ClipEdit.Source
        let reading: ClipEdit.Reading
        let isAhead: Bool
    }

    private struct State: Sendable {
        var asked: [ClipEdit.Reading: Duration] = [:]
        var shown: [ClipEdit.Reading: ClipEdit.Shot] = [:]
        var wanted: [Wanted] = []
        var isReading = false
        var failure: RenderingError?

        mutating func next() -> Wanted? {
            let left = wanted.drop { wanted in wanted.source.made != nil }
            (wanted, isReading) = (Array(left.dropFirst()), !left.isEmpty)
            return left.first
        }
    }

    private static let shares: Float = 64

    public let edit: ClipEdit
    private let state = Mutex(State())

    public init(_ edit: ClipEdit) { self.edit = edit }

    public func picture(at time: Duration) throws(RenderingError) -> (picture: ImageTexture, isExact: Bool)? {
        try shot(.picture, at: time).map { shot, isExact in (shot.picture, isExact) }
    }

    package func shot(_ reading: ClipEdit.Reading, at time: Duration) throws(RenderingError) -> (shot: ClipEdit.Shot, isExact: Bool)? {
        let source = try edit.source(of: reading, at: time, shares: Self.shares)
        let made = source?.made
        let pace = state.withLock { state in time - (state.asked.updateValue(time, forKey: reading) ?? time) }
        let ahead = try coming(after: time, by: pace).map { time throws(RenderingError) in try edit.source(of: reading, at: time, shares: Self.shares) }
        let now = [source].compacted().map { source in Wanted(source: source, reading: reading, isAhead: false) }
        let later = ahead.compacted().map { source in Wanted(source: source, reading: reading, isAhead: true) }
        let (starts, shown, failure) = state.withLock { state -> (Bool, ClipEdit.Shot?, RenderingError?) in
            let kept = state.wanted.filter { wanted in wanted.reading != reading || pace == .zero && wanted.isAhead }
            state.wanted = now + kept + later
            state.shown[reading] = made ?? state.shown[reading]
            return (!exchange(&state.isReading, with: true), state.shown[reading], state.failure)
        }
        switch starts {
        case true: Task { await read() }
        case false: ()
        }
        switch (source, made) {
        case (nil, _): return nil
        case (_, let made?): return (made, true)
        case (_, nil) where failure != nil: throw failure ?? .unmet(.requiredInput)
        case (let source?, nil):
            let latest = source.clip.latest(reading).map { picture in ClipEdit.Shot(picture: picture, pace: source.pace) }
            return (shown ?? latest).map { shot in (shot, false) }
        }
    }

    private func coming(after time: Duration, by pace: Duration) -> [Duration] {
        let reach: Duration = pace < .zero ? .milliseconds(-500) : .milliseconds(500)
        let (part, steps): (Double, [Duration]) = (pace / reach, [1, 2, 4, 8].map { step in time + pace * step })
        return part > 0 && part <= 0.5 ? steps + [edit.entry(from: time, toward: time + reach)].compacted() : []
    }

    private func read() async {
        while let wanted = state.withLock({ state in state.next() }) {
            let made = await Result { () async throws(RenderingError) in try await wanted.source.shot() }
            state.withLock { state in
                switch made {
                case .success(let shot):
                    state.failure = nil
                    state.shown[wanted.reading] = wanted.isAhead ? state.shown[wanted.reading] : shot
                case .failure(let error): (state.failure, state.wanted) = (error, [])
                }
            }
        }
    }
}
