internal import Encoding
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

extension Playback {
    struct Report: Sendable {
        struct Message: Decodable, Sendable {
            private enum Envelope: CodingKey {
                case diff
                case payload
            }

            private enum Field: CodingKey {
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
                let message = try decoder.container(keyedBy: Envelope.self)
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

        private struct Seek: Sendable {
            let id: UInt64
            let target: TimeInterval
            let trajectory: Trajectory
        }

        private let options: Adapter.Options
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
        private var attempts: [Seek] = []

        init(options: Adapter.Options) { self.options = options }

        var playback: Playback? {
            (parentApplication ?? application).flatMap { application in
                title.map { title in
                    Playback(
                        application: application, title: title, artist: artist, album: album, artwork: artwork, duration: duration, position: (attempts.last?.trajectory ?? base)?.position,
                        isPlaying: isPlaying == true)
                }
            }
        }

        private var speed: Double { isPlaying == true ? rate ?? 1 : 0 }
    }
}

extension Playback.Report {
    private consuming func following(_ base: Trajectory?, _ attempts: [Seek]) -> Self {
        (self.base, self.attempts) = (base, attempts)
        return self
    }

    // --- [TRANSITIONS]

    func applying(_ event: Event, at now: Moment) -> Self {
        func seek(_ id: UInt64, to target: TimeInterval, sent: Moment? = nil) -> Seek {
            Seek(id: id, target: target, trajectory: Trajectory(position: Playback.Position(seconds: target, date: now.date, rate: speed), sent: sent))
        }
        return switch event {
        case .message(let message): (continues(with: message) ? self : Self(options: options)).merging(message, at: now)
        case .seek(let id, let target): playback == nil ? self : following(base, attempts + [seek(id, to: target)])
        case .sent(let id): following(base, attempts.map { attempt in attempt.id == id && attempt.trajectory.sent == nil ? seek(id, to: attempt.target, sent: now) : attempt })
        case .seekSucceeded(let id):
            attempts.firstIndex { attempt in attempt.id == id && attempt.trajectory.sent != nil }.map { index in following(attempts[index].trajectory, Array(attempts[(index + 1)...])) } ?? self
        case .seekRefused(let id): following(base, attempts.filter { attempt in attempt.id != id })
        }
    }

    func canDispatch(_ id: UInt64) -> Bool {
        let isAttributed = application != nil || (lastPrimary == nil && parentApplication != nil)
        return isAttributed && title != nil && attempts.contains { attempt in attempt.id == id && attempt.trajectory.sent == nil }
    }

    // --- [MESSAGES]

    private func continues(with message: Message) -> Bool {
        let next = message.application.flatMap(\.self)
        return message.isPartial && (next == nil || lastPrimary == nil || next == lastPrimary)
    }

    private consuming func merging(_ message: Message, at now: Moment) -> Self {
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
        let (base, attempts): (Trajectory?, [Seek]) =
            switch (message.elapsed, trajectory(in: message, at: now)) {
            case (.some(nil), _): (nil, [])
            case (_, let sample?): (sample, self.attempts.filter { attempt in attempt.trajectory.sent == nil })
            default: (self.base, self.attempts)
            }
        let moving = speed == previousSpeed ? attempts : attempts.map { attempt in Seek(id: attempt.id, target: attempt.target, trajectory: attempt.trajectory.following(rate: speed, at: now.date)) }
        return following(base?.following(rate: speed, at: now.date), moving)
    }

    // --- [SAMPLES]

    private func trajectory(in message: Message, at now: Moment) -> Trajectory? {
        let date = message.date.flatMap(\.self)
        let elapsed = message.elapsed ?? (date != nil && attempts.isEmpty ? base?.measured : nil)
        return elapsed.flatMap { seconds in
            let sample = Playback.Position(seconds: seconds, date: date ?? now.date, rate: speed)
            let pending = attempts.last { $0.trajectory.sent != nil }
            let held = pending?.trajectory ?? base
            let settling = held?.sent.map { sent in sample.date < sent.date && sent.instant.duration(to: now.instant) < max(.zero, options.seekSettlingTime) } ?? false
            let recent = abs(now.date.timeIntervalSince(sample.date)) <= max(.zero, options.maximumSampleAge) / .seconds(1)
            let consistent = held.map { sample.rate == $0.position.rate && (pending != nil || sample.date >= $0.position.date) } ?? true
            return !settling && (recent || consistent) ? Trajectory(position: sample, measured: seconds, sent: held?.sent) : nil
        }
    }
}
