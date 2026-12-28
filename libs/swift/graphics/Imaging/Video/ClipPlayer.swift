public import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class ClipPlayer: Sendable {
    private struct State: Sendable {
        var asked: [ClipEdit.Reading: Duration] = [:]
        var now: [ClipEdit.Reading: ClipEdit.Source] = [:]
        var ahead: [ClipEdit.Reading: [ClipEdit.Source]] = [:]
        var shown: [ClipEdit.Reading: ClipEdit.Source] = [:]
        var isReading = false
        var failure: RenderingError?

        mutating func next() -> (source: ClipEdit.Source, reading: ClipEdit.Reading?)? {
            let wanted: [(source: ClipEdit.Source, reading: ClipEdit.Reading?)] = now.map { reading, source in (source, reading) } + ahead.values.joined().map { source in (source, nil) }
            let next = wanted.first { source, _ in source.clip.made(source.look) == nil }
            isReading = next != nil
            return next
        }
    }

    private static let preparation: Duration = .milliseconds(500)
    private static let shares: Float = 64

    public let edit: ClipEdit
    private let state = Mutex(State())

    public init(_ edit: ClipEdit) { self.edit = edit }

    public func picture(at time: Duration) throws(RenderingError) -> (picture: ImageTexture, isExact: Bool)? {
        try shot(.picture, at: time).map { shot, isExact in (shot.picture, isExact) }
    }

    package func shot(_ reading: ClipEdit.Reading, at time: Duration) throws(RenderingError) -> (shot: ClipEdit.Shot, isExact: Bool)? {
        let source = try edit.source(of: reading, at: time, shares: Self.shares)
        let pace = state.withLock { state in time - (state.asked.updateValue(time, forKey: reading) ?? time) }
        let coming = try coming(after: time, by: pace).map { time throws(RenderingError) in try edit.source(of: reading, at: time, shares: Self.shares) }
        let ahead = coming.enumerated().compactMap { step, source in source?.look.isBetween == true && (1...3).contains(step) ? nil : source }
        let (starts, failure) = state.withLock { state -> (Bool, RenderingError?) in
            (state.now[reading], state.ahead[reading]) = (source, pace == .zero ? state.ahead[reading] : ahead)
            return (!exchange(&state.isReading, with: true), state.failure)
        }
        switch starts {
        case true: Task { await read() }
        case false: ()
        }
        switch source.map({ source in (source: source, made: source.clip.made(source.look)) }) {
        case (let source, let made?)?:
            state.withLock { state in state.shown[reading] = source }
            return (ClipEdit.Shot(picture: made, pace: source.pace), true)
        case (_, nil)? where failure != nil: throw failure ?? .unmet(.requiredInput)
        case (let source, nil)?:
            let shown = state.withLock { state in state.shown[reading] }.flatMap { shown in shown.clip.made(shown.look).map { made in ClipEdit.Shot(picture: made, pace: shown.pace) } }
            let latest = source.look.form.flatMap { form in source.clip.latest(form) }.map { latest in ClipEdit.Shot(picture: latest, pace: source.pace) }
            return (shown ?? latest).map { shot in (shot, false) }
        case nil: return nil
        }
    }

    private func coming(after time: Duration, by pace: Duration) -> [Duration] {
        switch pace == .zero || abs(pace / Self.preparation) > 0.5 {
        case true: return []
        case false:
            let entry = edit.entry(from: time, toward: time + (pace > .zero ? Self.preparation : .zero - Self.preparation))
            return [1, 2, 4, 8].map { step in time + pace * step } + [entry].compactMap(\.self)
        }
    }

    private func read() async {
        while let (source, reading) = state.withLock({ state in state.next() }) {
            let made = await Result { () async throws(RenderingError) in try await source.clip.look(source.look, backward: source.isBackward) }
            state.withLock { state in
                switch (made, reading) {
                case (.success, let reading?):
                    (state.shown[reading], state.failure) = (source, nil)
                    state.now[reading] = state.now[reading] == source ? nil : state.now[reading]
                case (.success, nil):
                    state.failure = nil
                    state.ahead = state.ahead.mapValues { ahead in ahead.filter { other in other != source } }
                case (.failure(let error), _): (state.failure, state.now, state.ahead) = (error, [:], [:])
                }
            }
        }
    }
}
