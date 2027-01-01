internal import Algorithms
internal import AsyncAlgorithms
internal import Concurrency
internal import Encoding
public import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class ClipPlayer: Sendable {
    private struct Demand: Sendable {
        let source: ClipEdit.Source
        let outcome = Deferred<ClipEdit.Shot, RenderingError>()
        var task: Task<Void, Never>?
    }

    private struct Track: Sendable {
        var asked: Duration?
        var shown: ClipEdit.Shot?
        var demand: Demand?
        var prefetch: Worker<Void>?
        var upcoming: [ClipEdit.Source] = []
        var failed: (source: ClipEdit.Source, error: RenderingError)?
        var revision: UInt = 0
    }

    public let edit: ClipEdit
    private let shares: Float
    private let ahead: Duration
    private let tracks = Mutex<[ClipEdit.Channel: Track]>([:])

    public init(_ edit: ClipEdit, subframes: UInt32 = 64, prefetch: Duration = .milliseconds(500)) { (self.edit, shares, ahead) = (edit, Float(max(subframes, 1)), prefetch) }

    deinit {
        let retired = tracks.withLock { tracks in exchange(&tracks, with: [:]) }
        retired.values.forEach { track in
            track.demand?.task?.cancel()
            track.prefetch?.cancel()
        }
    }

    public func picture(at time: Duration) throws(RenderingError) -> (picture: ImageTexture, isExact: Bool)? {
        let (shot, isExact) = try shot(.init(.picture), at: time)
        return shot.map { shot in (shot.picture, isExact) }
    }

    public func shot(_ channel: ClipEdit.Channel, at time: Duration) throws(RenderingError) -> (shot: ClipEdit.Shot?, isExact: Bool) {
        let source = try edit.source(on: channel, at: time, shares: shares)
        let cached = source?.made
        let (previous, demand) = tracks.withLock { tracks in
            let previous = tracks[channel] ?? Track()
            let demand =
                cached == nil
                ? source.flatMap { source -> Demand? in
                    switch previous.demand {
                    case let current? where current.source.shows(source): current
                    case _ where previous.failed?.source.shows(source) == true: nil
                    default: Demand(source: source)
                    }
                } : nil
            tracks[channel] = Track(asked: time, shown: previous.shown, demand: demand, prefetch: previous.prefetch, revision: previous.revision &+ 1)
            return (previous, demand)
        }
        defer { extendLifetime(previous) }
        switch demand {
        case let selected? where selected.outcome !== previous.demand?.outcome:
            previous.demand?.task?.cancel()
            start(selected, on: channel)
        case nil:
            previous.demand?.task?.cancel()
            switch (cached, source, previous.failed) {
            case (nil, let source?, let failed?) where source.shows(failed.source): throw failed.error
            default: break
            }
        default: break
        }
        let upcoming = try source == nil ? [] : coming(on: channel, after: time, by: time - (previous.asked ?? time))
        let worker = upcoming.isEmpty ? nil : previous.prefetch ?? prefetch(on: channel)
        let answer = source.flatMap { source in demand?.outcome.result?.map { made in ClipEdit.Shot(picture: made.picture, pace: source.pace) } ?? (cached ?? source.made).map(Result.success) }
        let (ready, retired, decoder) = tracks.withLock { tracks -> (Worker<Void>?, Worker<Void>?, ClipDecoder?) in
            switch tracks[channel] {
            case var track? where track.revision == previous.revision &+ 1:
                track.prefetch = worker
                track.upcoming = upcoming
                switch answer {
                case .success(let shot)?: track.shown = shot
                case .failure?: track.demand = nil
                case nil: break
                }
                tracks[channel] = track
                return (worker, worker == nil ? previous.prefetch : nil, source?.clip)
            default: return (nil, nil, nil)
            }
        }
        retired?.cancel()
        ready?.yield(())
        switch (source, answer) {
        case (nil, _): return (nil, true)
        case (_, .failure(let error)?): throw error
        case (let source?, nil): return (previous.shown ?? source.clip.latest(on: channel), false)
        case (.some, .success(let shot)?):
            decoder?.show(shot, on: channel)
            return (shot, true)
        }
    }

    private func start(_ demand: Demand, on channel: ClipEdit.Channel) {
        let task = Task<Void, Never> { demand.outcome.resolve(with: await Result(catching: demand.source.shot)) }
        let obsolete = tracks.withLock { tracks -> Task<Void, Never>? in
            switch tracks[channel]?.demand {
            case let selected? where selected.outcome === demand.outcome:
                tracks[channel]?.demand?.task = task
                return nil
            default: return task
            }
        }
        obsolete?.cancel()
    }

    private func prefetch(on channel: ClipEdit.Channel) -> Worker<Void> {
        Worker(bufferingPolicy: .bufferingNewest(1)) { [weak self] _ in
            let work = self?.tracks.withLock { tracks in tracks[channel].map { track in (revision: track.revision, sources: track.upcoming) } }
            let pending = (work?.sources ?? []).async.prefix { [weak self] _ in !Task.isCancelled && self?.tracks.withLock { tracks in tracks[channel]?.revision } == work?.revision }.filter {
                source in source.made == nil
            }
            var failures = pending.compactMap { source in await Result(catching: source.shot).failure.map { error in (source, error) } }.makeAsyncIterator()
            switch await failures.next() {
            case let failure? where !Task.isCancelled:
                self?.tracks.withLock { tracks in
                    switch tracks[channel] {
                    case let track? where track.revision == work?.revision: tracks[channel]?.failed = failure
                    default: break
                    }
                }
            default: break
            }
        }
    }

    private func coming(on channel: ClipEdit.Channel, after time: Duration, by pace: Duration) throws(RenderingError) -> [ClipEdit.Source] {
        let direction = pace < .zero ? -1 : 1
        let (step, half) = (pace * direction, ahead / 2)
        let offsets = sequence(first: step) { offset in offset <= half ? offset * 2 : nil }
        let later = try step > .zero && step <= half ? offsets.map { offset throws(RenderingError) in try edit.source(on: channel, at: time + offset * direction, shares: shares) } : []
        let entry = try later.isEmpty ? nil : edit.entry(on: channel, from: time, toward: time + ahead * direction, shares: shares)
        return Array(chain(later, [entry]).compacted().uniqued())
    }
}
