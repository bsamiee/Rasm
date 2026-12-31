internal import Algorithms
internal import AsyncAlgorithms
internal import Concurrency
public import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class ClipPlayer: Sendable {
    private struct Channel: Hashable, Sendable {
        let reading: ClipEdit.Reading
        let eye: ImageFrame.Eye?
    }

    private struct Track: Sendable {
        var prefetch: Prefetch?
        var asked: Duration?
        var shown: ClipEdit.Shot?
        var demand: Demand?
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
        let (previous, demand, opening, pace) = tracks.withLock { tracks in
            let previous = tracks[channel] ?? Track()
            let pace = time - (previous.asked ?? time)
            let held = source.flatMap { source in previous.demand?.source.shows(source) == true ? previous.demand : nil }
            let opening = held == nil ? source.map(Demand.init) : nil
            let demand = held ?? opening
            tracks[channel] = Track(prefetch: previous.prefetch, asked: time, shown: previous.shown, demand: demand)
            return (previous, demand, opening, pace)
        }
        defer { extendLifetime(previous) }
        opening?.start()
        let upcoming = try source == nil ? [] : coming(on: channel, after: time, by: pace)
        let prefetch = upcoming.isEmpty ? nil : previous.prefetch ?? Prefetch()
        let answer = source.flatMap { source in demand?.result?.map { made in ClipEdit.Shot(picture: made.picture, pace: source.pace) } }
        let accepted = tracks.withLock { tracks in
            switch tracks[channel] {
            case var track? where track.demand === demand && track.asked == time:
                track.prefetch = prefetch
                switch answer {
                case .success(let shot)?: track.shown = shot
                case .failure?: track.demand = nil
                case nil: ()
                }
                tracks[channel] = track
                return true
            default: return false
            }
        }
        let updates = accepted ? prefetch : nil
        updates?.replace(upcoming)
        switch (source, answer) {
        case (nil, _): return (nil, true)
        case (_, .failure(let error)?): throw error
        case (let source?, nil): return (previous.shown ?? source.clip.latest(reading, eye: eye), false)
        case (let source?, .success(let shot)?):
            let decoder = accepted ? source.clip : nil
            decoder?.show(shot, for: source.look)
            return (shot, true)
        }
    }

    private func source(on channel: Channel, at time: Duration) throws(RenderingError) -> ClipEdit.Source? { try edit.source(of: channel.reading, at: time, eye: channel.eye, shares: shares) }

    private func coming(on channel: Channel, after time: Duration, by pace: Duration) throws(RenderingError) -> [ClipEdit.Source] {
        let direction = pace < .zero ? -1 : 1
        let (step, half) = (pace * direction, ahead / 2)
        let offsets = step == .zero || step > half ? [] : Array(sequence(first: step) { offset in offset <= half ? offset * 2 : nil })
        let later = try offsets.map { offset throws(RenderingError) in try source(on: channel, at: time + offset * direction) }
        let entry = try offsets.isEmpty ? nil : edit.entry(of: channel.reading, from: time, toward: time + ahead * direction, eye: channel.eye, shares: shares)
        return Array((later + [entry]).compactMap(\.self).uniqued())
    }
}

private final class Demand: Sendable {
    let source: ClipEdit.Source
    private let outcome = Deferred<ClipEdit.Shot, RenderingError>()
    private let read = Mutex<Task<Void, Never>?>(nil)

    init(_ source: ClipEdit.Source) { self.source = source }

    func start() {
        switch source.made {
        case let shot?: outcome.resolve(shot)
        case nil:
            let task = Task<Void, Never> { [source, outcome] in outcome.resolve(with: await Result { () async throws(RenderingError) in try await source.shot() }) }
            read.withLock { read in read = task }
        }
    }

    deinit { read.withLock(\.self)?.cancel() }

    var result: Result<ClipEdit.Shot, RenderingError>? { outcome.result ?? source.made.map(Result.success) }
}

private final class Prefetch: Sendable {
    private let requests: AsyncStream<[ClipEdit.Source]>.Continuation
    private let reader: Task<Void, Never>

    init() {
        let (stream, requests) = AsyncStream<[ClipEdit.Source]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.requests = requests
        reader = Task { await stream.forEach { sources in await sources.lazy.filter { source in !Task.isCancelled && source.made == nil }.async.forEach { source in _ = try? await source.shot() } } }
    }

    deinit {
        requests.finish()
        reader.cancel()
    }

    func replace(_ sources: [ClipEdit.Source]) { requests.yield(sources) }
}
