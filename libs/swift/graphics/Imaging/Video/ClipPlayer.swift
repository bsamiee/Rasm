internal import Concurrency
internal import DequeModule
public import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class ClipPlayer: Sendable {
    private struct Channel: Hashable, Sendable {
        let reading: ClipEdit.Reading
        let eye: ImageFrame.Eye?
    }

    private struct Track: Sendable {
        let prefetch = Prefetch()
        var asked: Duration?
        var shown: ClipEdit.Shot?
        private var demand: Demand?
        private var late: Demand?

        mutating func ask(_ source: ClipEdit.Source?, isJump: Bool) -> Demand? {
            let held = source.flatMap { source in demand.flatMap { demand in demand.source.shows(source) ? demand : nil } }
            let pending = [late, held == nil ? demand : nil].lazy.compactMap(\.self).first { other in other.result == nil }
            shown = late?.shot ?? shown
            late = isJump ? nil : pending
            demand = held ?? source.map(Demand.init)
            return demand
        }

        mutating func accept(_ shot: ClipEdit.Shot) { (shown, late) = (shot, nil) }
    }

    public let edit: ClipEdit
    private let shares: Float
    private let ahead: Duration
    private let tracks = Mutex<[Channel: Track]>([:])

    public init(_ edit: ClipEdit, subframes: UInt32 = 64, prefetch: Duration = .milliseconds(500)) { (self.edit, shares, ahead) = (edit, Float(max(subframes, 1)), prefetch) }

    public func picture(at time: Duration) throws(RenderingError) -> (picture: ImageTexture, isExact: Bool)? {
        let (shot, isExact) = try shot(.picture, at: time)
        return shot.map { shot in (shot.picture, isExact) }
    }

    package func shot(_ reading: ClipEdit.Reading, at time: Duration, eye: ImageFrame.Eye? = nil) throws(RenderingError) -> (shot: ClipEdit.Shot?, isExact: Bool) {
        let channel = Channel(reading: reading, eye: eye)
        let source = try source(on: channel, at: time)
        let (pace, prefetch) = tracks.withLock { tracks in
            var track = tracks[channel] ?? Track()
            let asked = exchange(&track.asked, with: time) ?? time
            tracks[channel] = track
            return (time - asked, track.prefetch)
        }
        let isJump = max(pace, .zero - pace) > ahead / 2
        let coming = try coming(on: channel, after: time, by: pace)
        let (demand, shown) = tracks.withLock { tracks in (tracks[channel]?.ask(source, isJump: isJump), tracks[channel]?.shown) }
        prefetch.replace(pace == .zero ? nil : coming, isJump: isJump)
        switch (source, demand?.result) {
        case (nil, _): return (nil, true)
        case (_, .failure(let error)?): throw error
        case (let source?, nil): return (shown ?? source.clip.latest(reading, eye: eye), false)
        case (let source?, .success(let made)?):
            let shot = ClipEdit.Shot(picture: made.picture, pace: source.pace)
            tracks.withLock { tracks in tracks[channel]?.accept(shot) }
            source.clip.show(shot, for: source.look)
            return (shot, true)
        }
    }

    private func source(on channel: Channel, at time: Duration) throws(RenderingError) -> ClipEdit.Source? {
        try edit.source(of: channel.reading, at: time, eye: channel.eye, shares: shares)
    }

    private func coming(on channel: Channel, after time: Duration, by pace: Duration) throws(RenderingError) -> [ClipEdit.Source] {
        let direction = pace < .zero ? -1 : 1
        let (step, half) = (pace * direction, ahead / 2)
        let offsets = step == .zero || step > half ? [] : Array(sequence(first: step) { offset in offset <= half ? offset * 2 : nil })
        let later = try offsets.map { offset throws(RenderingError) in try source(on: channel, at: time + offset * direction) }
        let entry = try offsets.isEmpty ? nil : edit.entry(of: channel.reading, from: time, toward: time + ahead * direction, eye: channel.eye, shares: shares)
        return (later + [entry]).compactMap(\.self)
    }
}

private final class Demand: Sendable {
    let source: ClipEdit.Source
    private let outcome = Deferred<ClipEdit.Shot, RenderingError>()
    private let read: Task<Void, Never>

    init(_ source: ClipEdit.Source) {
        self.source = source
        read = Task { [outcome] in outcome.resolve(with: await Result { () async throws(RenderingError) in try await source.shot() }) }
    }

    deinit { read.cancel() }

    var result: Result<ClipEdit.Shot, RenderingError>? { outcome.result ?? source.made.map(Result.success) }

    var shot: ClipEdit.Shot? { try? result?.get() }
}

private final class Prefetch: Sendable {
    private struct State: Sendable {
        var wanted: Deque<ClipEdit.Source> = []
        var reader: Task<Void, Never>?
    }

    private let state = Mutex(State())

    deinit { state.withLock(\.reader)?.cancel() }

    func replace(_ sources: [ClipEdit.Source]?, isJump: Bool) {
        let coming = AsyncStream<ClipEdit.Source>(unfolding: { [weak self] in self?.next() })
        state.withLock { state in
            let (reader, obsolete) = isJump ? (nil, state.reader) : (state.reader, nil)
            obsolete?.cancel()
            state.wanted = sources.map { sources in Deque(sources) } ?? state.wanted
            state.reader = reader ?? Task { await coming.forEach { source in _ = await Result { () async throws(RenderingError) in try await source.shot() } } }
        }
    }

    private func next() -> ClipEdit.Source? {
        state.withLock { state in
            let next = Task.isCancelled ? nil : state.wanted.first { source in source.made == nil }
            state.wanted.removeFirst(next.flatMap { next in state.wanted.firstIndex(of: next) }.map { index in index + 1 } ?? 0)
            state.reader = next == nil && !Task.isCancelled ? nil : state.reader
            return next
        }
    }
}
