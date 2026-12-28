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
                func seconds(_ field: Field) throws(any Error) -> TimeInterval?? { try change(field, as: Double.self).map { micros in micros.map { micros in micros / 1_000_000 } } }
                isPartial = try message.decode(Bool.self, forKey: .diff)
                parentApplication = try change(.parentApplicationBundleIdentifier)
                application = try change(.bundleIdentifier)
                title = try change(.title)
                artist = try change(.artist)
                album = try change(.album)
                artwork = try change(.artworkData)
                duration = try seconds(.durationMicros)
                elapsed = try seconds(.elapsedTimeMicros)
                date = try seconds(.timestampEpochMicros).map { seconds in seconds.map(Date.init(timeIntervalSince1970:)) }
                rate = try change(.playbackRate)
                isPlaying = try change(.playing)
            }
        }

        enum Event: Sendable {
            case message(Message)
            case seek(to: TimeInterval)
            case seekRefused(at: Date)
        }

        private struct Seek: Sendable {
            let date: Date
            var origin: Position?
            var isPending = true
        }

        private let maximumSampleAge: Duration
        private let seekSettlingTime: Duration
        private var parentApplication: String?
        private var application: String?
        private var title: String?
        private var artist: String?
        private var album: String?
        private var artwork: Data?
        private var duration: TimeInterval?
        private var elapsed: TimeInterval?
        private var rate: Double?
        private var isPlaying: Bool?
        private var position: Position?
        private var seek: Seek?

        init(maximumSampleAge: Duration, seekSettlingTime: Duration) { (self.maximumSampleAge, self.seekSettlingTime) = (maximumSampleAge, seekSettlingTime) }

        var playback: Playback? {
            (parentApplication ?? application).flatMap { application in
                title.map { title in
                    Playback(
                        application: application, title: title, artist: artist, album: album, artwork: artwork, duration: duration.flatMap { seconds in seconds > 0 ? seconds : nil },
                        position: position, isPlaying: isPlaying == true)
                }
            }
        }

        private var speed: Double { isPlaying == true ? rate ?? 1 : 0 }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Playback.Report {
    func applying(_ event: Event, at now: Date) -> Self {
        switch event {
        case .message(let message): (message.isPartial ? self : Self(maximumSampleAge: maximumSampleAge, seekSettlingTime: seekSettlingTime)).merging(message, at: now)
        case .seek(let seconds): placed(at: Playback.Position(seconds: seconds, date: now, rate: speed), by: Seek(date: now, origin: position))
        case .seekRefused(let date) where seek?.date == date && seek?.isPending == true: placed(at: seek?.origin, by: nil)
        case .seekRefused: self
        }
    }

    private func placed(at position: Playback.Position?, by seek: Seek?) -> Self {
        var report = self
        (report.position, report.seek) = (position, seek)
        return report
    }

    private func merging(_ message: Message, at now: Date) -> Self {
        var report = self
        report.parentApplication = message.parentApplication ?? parentApplication
        report.application = message.application ?? application
        report.title = message.title ?? title
        report.artist = message.artist ?? artist
        report.album = message.album ?? album
        report.artwork = message.artwork ?? artwork
        report.duration = message.duration ?? duration
        report.rate = message.rate ?? rate
        report.isPlaying = message.isPlaying ?? isPlaying
        let speed = report.speed
        let date = message.date.flatMap(\.self) ?? message.elapsed.map { _ in now }
        let measured = message.elapsed ?? (seek?.isPending == true ? nil : elapsed)
        let sample = measured.flatMap { elapsed in date.map { date in Playback.Position(seconds: elapsed, date: date, rate: speed) } }
        func carried(_ held: Playback.Position) -> Playback.Position { held.rate == speed ? held : Playback.Position(seconds: held.seconds(at: now), date: now, rate: speed) }
        switch (message.elapsed, sample) {
        case (.some(nil), _):
            report.elapsed = nil
            return report.placed(at: nil, by: nil)
        case (_, let sample?) where position.map({ held in supersedes(sample, held, at: now) }) ?? true:
            report.elapsed = sample.seconds
            report.position = sample
            report.seek?.isPending = false
        default:
            report.position = position.map(carried)
            report.seek?.origin = seek?.origin.map(carried)
        }
        return report
    }

    private func supersedes(_ sample: Playback.Position, _ held: Playback.Position, at now: Date) -> Bool {
        let isCurrent = abs(now.timeIntervalSince(sample.date)) <= maximumSampleAge / .seconds(1)
        let isLater = sample.date >= held.date || seek?.isPending == true
        let precedesSeek = seek.map { seek in sample.date < seek.date && now.timeIntervalSince(seek.date) < seekSettlingTime / .seconds(1) } ?? false
        return !precedesSeek && (isCurrent || (isLater && sample.rate == held.rate))
    }
}
