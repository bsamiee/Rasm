public import Foundation
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Playback: Equatable, Sendable {
    @MemberwiseInit(.public) public struct Position: Equatable, Sendable {
        public let seconds: TimeInterval
        public let date: Date
        public let rate: Double

        public func seconds(at now: Date) -> TimeInterval { (seconds + rate * now.timeIntervalSince(date)).flooredAtZero }
    }

    public enum Action: Equatable, Sendable {
        case pause
        case skip(by: Duration)
    }

    public let application: String
    public let title: String
    public var artist: String? = nil
    public var album: String? = nil
    public var artwork: Data? = nil
    public var duration: TimeInterval? = nil
    public var position: Position? = nil
    public var isPlaying: Bool = false

    public func elapsed(at now: Date) -> TimeInterval? { position.flatMap { position in bounded(position.seconds(at: now)) } }
    public func seekTarget(by offset: Duration, at now: Date) -> TimeInterval? { elapsed(at: now).flatMap { elapsed in bounded(elapsed + offset / .seconds(1)) } }

    private func bounded(_ seconds: TimeInterval) -> TimeInterval? {
        let end = duration.flatMap { duration in duration.isFinite && duration > 0 ? duration : nil } ?? .infinity
        return seconds.isFinite ? min(seconds.flooredAtZero, end) : nil
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension TimeInterval { var flooredAtZero: Self { isFinite ? max(0, self) : self } }
