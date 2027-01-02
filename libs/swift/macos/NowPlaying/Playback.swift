public import Foundation
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Playback: Equatable, Sendable {
    @MemberwiseInit(.public) public struct Position: Equatable, Sendable {
        public let seconds: TimeInterval
        public let date: Date
        public let rate: Double

        public func seconds(at now: Date) -> TimeInterval {
            let value = projected(at: now)
            return Playback.bounded(value, duration: nil) ?? value
        }

        fileprivate func projected(at now: Date) -> TimeInterval { seconds.addingProduct(rate, now.timeIntervalSince(date)) }
    }

    public enum Action: Equatable, Sendable {
        case pause
        case resume
        case skip(by: Duration)
    }

    public struct Identity: Hashable, Sendable {
        public let application: String
        public let identifier: String?
        public let title: String
        public let artist: String?
        public let album: String?
    }

    public let application: String
    public let title: String
    public var artist: String? = nil
    public var album: String? = nil
    public var artwork: Data? = nil
    public var duration: TimeInterval? = nil
    public var position: Position? = nil
    public var isPlaying: Bool = false
    public var trackIdentifier: String? = nil
    public var artworkURL: URL? = nil

    public var identity: Identity { Identity(application: application, identifier: trackIdentifier, title: title, artist: artist, album: album) }

    public func elapsed(at now: Date) -> TimeInterval? { position.flatMap { Self.bounded($0.projected(at: now), duration: duration) } }
    public func seekTarget(by offset: Duration, at now: Date) -> TimeInterval? { seek(by: offset, at: now)?.target }

    func seek(by offset: Duration, at now: Date) -> (current: TimeInterval, target: TimeInterval)? {
        elapsed(at: now).flatMap { current in Self.bounded(current + offset / .seconds(1), duration: duration).map { (current, $0) } }
    }

    static func bounded(_ seconds: TimeInterval, duration: TimeInterval?) -> TimeInterval? {
        let end = duration.flatMap { duration in duration.isFinite && duration > 0 ? duration : nil } ?? .infinity
        return seconds.isFinite ? min(max(0, seconds), end) : nil
    }
}
