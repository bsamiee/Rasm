internal import DequeModule
public import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class ClipPlayer: Sendable {
    private struct Wanted: Sendable {
        let source: ClipEdit.Source
        let isAhead: Bool
    }

    private struct State: Sendable {
        var asked: [ClipEdit.Reading: Duration] = [:]
        var shown: [ClipEdit.Reading: ClipEdit.Shot] = [:]
        var wanted: Deque<Wanted> = []
        var isReading = false
        var failure: RenderingError?

        mutating func next() -> Wanted? {
            let completed = wanted.prefix { $0.source.made != nil }.count
            wanted.removeFirst(completed)
            isReading = !wanted.isEmpty
            return wanted.popFirst()
        }
    }

    public let edit: ClipEdit
    private let shares: Float
    private let prefetch: Duration
    private let state = Mutex(State())

    public init(_ edit: ClipEdit, subframes: UInt32 = 64, prefetch: Duration = .milliseconds(500)) { (self.edit, shares, self.prefetch) = (edit, Float(max(subframes, 1)), prefetch) }

    public func picture(at time: Duration) throws(RenderingError) -> (picture: ImageTexture, isExact: Bool)? { try shot(.picture, at: time).map { shot, isExact in (shot.picture, isExact) } }

    package func shot(_ reading: ClipEdit.Reading, at time: Duration) throws(RenderingError) -> (shot: ClipEdit.Shot, isExact: Bool)? {
        let source = try edit.source(of: reading, at: time, shares: shares)
        let made = source?.made
        let pace = state.withLock { state in time - (state.asked.updateValue(time, forKey: reading) ?? time) }
        let ahead = try coming(after: time, by: pace).map { time throws(RenderingError) in try edit.source(of: reading, at: time, shares: shares) }
        let later = ahead.compactMap { $0.map { source in Wanted(source: source, isAhead: true) } }
        let (starts, shown, failure) = state.withLock { state -> (Bool, ClipEdit.Shot?, RenderingError?) in
            state.wanted.removeAll { wanted in wanted.source.look.reading == reading && (pace != .zero || !wanted.isAhead) }
            source.map { source in state.wanted.prepend(Wanted(source: source, isAhead: false)) }
            state.wanted.append(contentsOf: later)
            state.shown[reading] = made ?? state.shown[reading]
            return (!state.wanted.isEmpty && !exchange(&state.isReading, with: true), state.shown[reading], state.failure)
        }
        switch starts {
        case true: Task { await read() }
        case false: ()
        }
        switch (source, made, failure) {
        case (nil, _, _): return nil
        case (_, let made?, _): return (made, true)
        case (_, nil, let error?): throw error
        case (let source?, nil, nil):
            let latest = source.clip.latest(reading).map { picture in ClipEdit.Shot(picture: picture, pace: source.pace) }
            return (shown ?? latest).map { shot in (shot, false) }
        }
    }

    private func coming(after time: Duration, by pace: Duration) -> [Duration] {
        let direction = pace < .zero ? -1 : 1
        let (step, half) = (pace * direction, prefetch / 2)
        switch step {
        case let step where step == .zero || step > half: return []
        default:
            let steps = sequence(first: step) { offset in offset <= half ? offset * 2 : nil }
            let entry = edit.entry(from: time, toward: time + prefetch * direction)
            return steps.map { time + $0 * direction } + [entry].compactMap(\.self)
        }
    }

    private func read() async {
        while let wanted = state.withLock({ state in state.next() }) {
            let made = await Result { () async throws(RenderingError) in try await wanted.source.shot() }
            state.withLock { state in
                switch made {
                case .success(let shot):
                    state.failure = nil
                    let reading = wanted.source.look.reading
                    state.shown[reading] = wanted.isAhead ? state.shown[reading] : shot
                case .failure(let error): (state.failure, state.wanted) = (error, [])
                }
            }
        }
    }
}
