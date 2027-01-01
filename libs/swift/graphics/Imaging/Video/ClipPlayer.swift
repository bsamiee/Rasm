internal import Algorithms
internal import AsyncAlgorithms
internal import Concurrency
public import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class ClipPlayer: Sendable {
    private struct Track: Sendable {
        var prefetch: Prefetch?
        var asked: Duration?
        var shown: ClipEdit.Shot?
        var demand: Demand?
    }

    public let edit: ClipEdit
    private let shares: Float
    private let ahead: Duration
    private let tracks = Mutex<[ClipEdit.Channel: Track]>([:])

    public init(_ edit: ClipEdit, subframes: UInt32 = 64, prefetch: Duration = .milliseconds(500)) { (self.edit, shares, ahead) = (edit, Float(max(subframes, 1)), prefetch) }

    public func picture(at time: Duration) throws(RenderingError) -> (picture: ImageTexture, isExact: Bool)? {
        let (shot, isExact) = try shot(.init(.picture), at: time)
        return shot.map { shot in (shot.picture, isExact) }
    }

    package func shot(_ channel: ClipEdit.Channel, at time: Duration) throws(RenderingError) -> (shot: ClipEdit.Shot?, isExact: Bool) {
        let source = try edit.source(on: channel, at: time, shares: shares)
        let cached = source?.made
        let (previous, demand) = tracks.withLock { tracks in
            let previous = tracks[channel] ?? Track()
            let demand = cached == nil ? source.map { source in previous.demand.flatMap { demand in demand.source.shows(source) ? demand : nil } ?? Demand(source) } : nil
            tracks[channel] = Track(prefetch: previous.prefetch, asked: time, shown: previous.shown, demand: demand)
            return (previous, demand)
        }
        defer { extendLifetime(previous) }
        let upcoming = try source == nil ? [] : coming(on: channel, after: time, by: time - (previous.asked ?? time))
        let prefetch = upcoming.isEmpty ? nil : previous.prefetch ?? Prefetch()
        let answer = source.flatMap { source in demand?.outcome.result?.map { made in ClipEdit.Shot(picture: made.picture, pace: source.pace) } ?? (cached ?? source.made).map(Result.success) }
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
        case (let source?, nil): return (previous.shown ?? source.clip.latest(on: channel), false)
        case (let source?, .success(let shot)?):
            let decoder = accepted ? source.clip : nil
            decoder?.show(shot, on: channel)
            return (shot, true)
        }
    }

    private func coming(on channel: ClipEdit.Channel, after time: Duration, by pace: Duration) throws(RenderingError) -> [ClipEdit.Source] {
        let direction = pace < .zero ? -1 : 1
        let (step, half) = (pace * direction, ahead / 2)
        let offsets = sequence(first: step) { offset in offset <= half ? offset * 2 : nil }
        let later = try step > .zero && step <= half ? offsets.map { offset throws(RenderingError) in try edit.source(on: channel, at: time + offset * direction, shares: shares) } : []
        let entry = try later.isEmpty ? nil : edit.entry(on: channel, from: time, toward: time + ahead * direction, shares: shares)
        return Array((later + [entry]).compactMap(\.self).uniqued())
    }
}

private final class Demand: Sendable {
    let source: ClipEdit.Source
    let outcome = Deferred<ClipEdit.Shot, RenderingError>()
    private let read: Task<Void, Never>

    init(_ source: ClipEdit.Source) {
        self.source = source
        read = Task { [outcome] in outcome.resolve(with: await Result { () async throws(RenderingError) in try await source.shot() }) }
    }

    deinit { read.cancel() }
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
