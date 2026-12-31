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
                func change<Value: Decodable>(_ field: Field, as type: Value.Type = Value.self) throws(any Error) -> Value?? {
                    payload.contains(field) ? .some(try payload.superDecoder(forKey: field).singleValueContainer().decodeIfMatching(type)) : nil
                }
                func text(_ field: Field) throws(any Error) -> String?? { try change(field, as: String.self).map { text in text.flatMap { text in text.allSatisfy(\.isWhitespace) ? nil : text } } }
                func seconds(_ field: Field) throws(any Error) -> TimeInterval?? {
                    try change(field, as: Double.self).map { micros in micros.flatMap { micros in micros.isFinite ? micros / 1_000_000 : nil } }
                }
                isPartial = try message.decode(Bool.self, forKey: .diff)
                parentApplication = try text(.parentApplicationBundleIdentifier)
                application = try text(.bundleIdentifier)
                title = try text(.title)
                artist = try change(.artist)
                album = try change(.album)
                artwork = try change(.artworkData, as: String.self).map { encoded in encoded.flatMap { encoded in Data(base64Encoded: encoded) } }
                duration = try seconds(.durationMicros).map { seconds in seconds.flatMap { seconds in seconds > 0 ? seconds : nil } }
                elapsed = try seconds(.elapsedTimeMicros)
                date = try seconds(.timestampEpochMicros).map { seconds in seconds.map(Date.init(timeIntervalSince1970:)) }
                rate = try change(.playbackRate, as: Double.self).map { rate in rate.flatMap { $0.isFinite ? $0 : nil } }
                isPlaying = try change(.playing)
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
        private var dispatched: Trajectory? { attempts.last { attempt in attempt.trajectory.sent != nil }?.trajectory ?? base }
    }
}

extension Playback.Report {
    private func following(_ base: Trajectory?, _ attempts: [Seek]) -> Self {
        var report = self
        (report.base, report.attempts) = (base, attempts)
        return report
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

    private func merging(_ message: Message, at now: Moment) -> Self {
        var report = self
        report.parentApplication = message.parentApplication ?? parentApplication
        report.application = message.application ?? application
        report.lastPrimary = report.application ?? lastPrimary
        report.title = message.title ?? title
        report.artist = message.artist ?? artist
        report.album = message.album ?? album
        report.artwork = message.artwork ?? artwork
        report.duration = message.duration ?? duration
        report.rate = message.rate ?? rate
        report.isPlaying = message.isPlaying ?? isPlaying
        let speed = report.speed
        let sample = position(in: message, at: now.date, rate: speed)
        let (base, attempts): (Trajectory?, [Seek]) =
            switch (message.elapsed, sample) {
            case (.some(nil), _): (nil, [])
            case (_, let sample?) where supersedes(sample, at: now):
                (Trajectory(position: sample, measured: sample.seconds, sent: dispatched?.sent), self.attempts.filter { attempt in attempt.trajectory.sent == nil })
            default: (self.base, self.attempts)
            }
        let moving = speed == self.speed ? attempts : attempts.map { attempt in Seek(id: attempt.id, target: attempt.target, trajectory: attempt.trajectory.following(rate: speed, at: now.date)) }
        return report.following(base?.following(rate: speed, at: now.date), moving)
    }

    // --- [SAMPLES]

    private func position(in message: Message, at now: Date, rate: Double) -> Playback.Position? {
        let date = message.date.flatMap(\.self)
        let seconds = message.elapsed ?? (date != nil && attempts.isEmpty ? base?.measured : nil)
        return seconds.map { seconds in Playback.Position(seconds: seconds, date: date ?? now, rate: rate) }
    }

    private func supersedes(_ sample: Playback.Position, at now: Moment) -> Bool {
        dispatched.map { held in
            let isSettling = held.sent.map { sent in sample.date < sent.date && sent.instant.duration(to: now.instant) < max(.zero, options.seekSettlingTime) } ?? false
            let isRecent = abs(now.date.timeIntervalSince(sample.date)) <= max(.zero, options.maximumSampleAge) / .seconds(1)
            let isAwaited = attempts.contains { attempt in attempt.trajectory.sent != nil }
            return !isSettling && (isRecent || (sample.rate == held.position.rate && (isAwaited || sample.date >= held.position.date)))
        } ?? true
    }
}
