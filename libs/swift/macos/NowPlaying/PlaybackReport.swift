internal import Encoding
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

extension Playback {
    struct Report: Sendable {
        struct Message: Decodable, Sendable {
            private enum Field: CodingKey {
                case diff
                case payload
                case parentApplicationBundleIdentifier
                case bundleIdentifier
                case title
                case artist
                case album
                case artworkData
                case durationMicros
                case elapsedTimeMicros
                case timestampEpochMicros
                case playbackRate
                case playing
            }

            let isPartial: Bool
            let parentApplication: String??
            let application: String??
            let title: String??
            let artist: String??
            let album: String??
            let artwork: Data??
            let duration: TimeInterval??
            let elapsed: TimeInterval??
            let date: Date??
            let rate: Double??
            let isPlaying: Bool??

            init(from decoder: any Decoder) throws(any Error) {
                let message = try decoder.container(keyedBy: Field.self)
                let payload = try message.nestedContainer(keyedBy: Field.self, forKey: .payload)
                func change<Value: Decodable, Output>(_ field: Field, _ transform: (Value) -> Output?) throws(any Error) -> Output?? {
                    payload.contains(field) ? .some(try payload.superDecoder(forKey: field).singleValueContainer().decodeIfMatching(Value.self).flatMap(transform)) : nil
                }
                func text(_ value: String) -> String? { value.allSatisfy(\.isWhitespace) ? nil : value }
                func seconds(_ micros: Double) -> TimeInterval? { micros.isFinite ? micros / Double(USEC_PER_SEC) : nil }
                isPartial = try message.decode(Bool.self, forKey: .diff)
                parentApplication = try change(.parentApplicationBundleIdentifier, text)
                application = try change(.bundleIdentifier, text)
                title = try change(.title, text)
                artist = try change(.artist, Optional.some)
                album = try change(.album, Optional.some)
                artwork = try change(.artworkData) { (encoded: String) in Data(base64Encoded: encoded) }
                duration = try change(.durationMicros) { micros in seconds(micros).flatMap { $0 > 0 ? $0 : nil } }
                elapsed = try change(.elapsedTimeMicros, seconds)
                date = try change(.timestampEpochMicros) { seconds($0).map(Date.init(timeIntervalSince1970:)) }
                rate = try change(.playbackRate) { (value: Double) in value.isFinite ? value : nil }
                isPlaying = try change(.playing, Optional.some)
            }
        }

        enum Event: Sendable {
            case message(Message)
            case seek(id: UInt64, to: TimeInterval)
            case sent(id: UInt64)
            case seekSucceeded(id: UInt64)
            case seekRefused(id: UInt64)
        }

        struct Moment: Sendable {
            var date = Date.now
            var instant = ContinuousClock.now
        }

        private struct Trajectory: Sendable {
            let position: Position
            var measured: TimeInterval? = nil
            var sent: Moment? = nil

            func following(rate: Double, at now: Date) -> Self {
                position.rate == rate ? self : Self(position: Position(seconds: position.seconds(at: now), date: now, rate: rate), measured: measured, sent: sent)
            }
        }

        private let timing: (maximumSampleAge: TimeInterval, seekSettlingTime: Duration)
        private var parentApplication: String?
        private var application: String?
        private var lastPrimary: String?
        private var title: String?
        private var artist: String?
        private var album: String?
        private var artwork: Data?
        private var duration: TimeInterval?
        private var rate: Double?
        private var isPlaying: Bool?
        private var base: Trajectory?
        private var attempts: [(id: UInt64, target: TimeInterval, trajectory: Trajectory)] = []

        var playback: Playback? {
            switch (parentApplication ?? application, title) {
            case (let application?, let title?):
                Playback(
                    application: application, title: title, artist: artist, album: album, artwork: artwork, duration: duration, position: attempts.last?.trajectory.position ?? base?.position,
                    isPlaying: isPlaying == true)
            default: nil
            }
        }

        private var speed: Double { isPlaying == true ? rate ?? 1 : 0 }
        private var isAttributed: Bool { title != nil && (application != nil || (lastPrimary == nil && parentApplication != nil)) }
    }
}

extension Playback.Report {
    init(options: Playback.Adapter.Options) { self.init(timing: (max(.zero, options.maximumSampleAge) / .seconds(1), max(.zero, options.seekSettlingTime))) }

    consuming func applying(_ event: Event, at now: Moment) -> Self {
        apply(event, at: now)
        return self
    }

    @discardableResult mutating func apply(_ event: Event, at now: Moment) -> Bool {
        switch event {
        case .message(let message):
            let next = message.application.flatMap(\.self)
            let continues = message.isPartial && (next == nil || lastPrimary == nil || next == lastPrimary)
            self = continues ? self : Self(timing: timing)
            merge(message, at: now)
        case .seek(let id, let target) where isAttributed:
            let position = Playback.Position(seconds: target, date: now.date, rate: speed)
            attempts.append((id, target, Trajectory(position: position)))
        case .seek: return false
        case .sent(let id):
            switch queuedIndex(for: id) {
            case let index? where isAttributed:
                let position = Playback.Position(seconds: attempts[index].target, date: now.date, rate: speed)
                attempts[index].trajectory = Trajectory(position: position, sent: now)
            case let index?:
                attempts.remove(at: index)
                return false
            case nil: return false
            }
        case .seekSucceeded(let id), .seekRefused(let id):
            switch (event, attempts.firstIndex { $0.id == id }) {
            case (.seekSucceeded, let index?) where attempts[index].trajectory.sent != nil:
                base = attempts[index].trajectory
                attempts.removeSubrange(...index)
            case (.seekRefused, let index?): attempts.remove(at: index)
            default: return false
            }
        }
        return true
    }

    func canDispatch(_ id: UInt64) -> Bool { isAttributed && queuedIndex(for: id) != nil }

    private func queuedIndex(for id: UInt64) -> Int? { attempts.firstIndex { $0.id == id && $0.trajectory.sent == nil } }

    private mutating func merge(_ message: Message, at now: Moment) {
        let previousSpeed = self.speed
        parentApplication = message.parentApplication ?? parentApplication
        application = message.application ?? application
        lastPrimary = application ?? lastPrimary
        title = message.title ?? title
        artist = message.artist ?? artist
        album = message.album ?? album
        artwork = message.artwork ?? artwork
        duration = message.duration ?? duration
        rate = message.rate ?? rate
        isPlaying = message.isPlaying ?? isPlaying
        let speed = self.speed
        let date = message.date.flatMap(\.self)
        let elapsed = message.elapsed ?? (date != nil && attempts.isEmpty ? base?.measured : nil)
        switch (message.elapsed, elapsed) {
        case (.some(nil), _): (base, attempts) = (nil, [])
        case (_, let seconds?): sample(Playback.Position(seconds: seconds, date: date ?? now.date, rate: speed), at: now)
        case (_, nil): break
        }
        base = base?.following(rate: speed, at: now.date)
        attempts = speed == previousSpeed ? attempts : attempts.map { ($0.id, $0.target, $0.trajectory.following(rate: speed, at: now.date)) }
    }

    private mutating func sample(_ sample: Playback.Position, at now: Moment) {
        let submitted = attempts.indices(where: { $0.trajectory.sent != nil })
        let held = attempts[submitted].last?.trajectory ?? base
        let settling = held?.sent.map { sent in sample.date < sent.date && sent.instant.duration(to: now.instant) < timing.seekSettlingTime } ?? false
        let recent = abs(now.date.timeIntervalSince(sample.date)) <= timing.maximumSampleAge
        let consistent = held.map { sample.rate == $0.position.rate && (!submitted.isEmpty || sample.date >= $0.position.date) } ?? true
        let accepted = !settling && (recent || consistent)
        base = accepted ? Trajectory(position: sample, measured: sample.seconds, sent: held?.sent) : base
        attempts.removeSubranges(accepted ? submitted : RangeSet())
    }
}
