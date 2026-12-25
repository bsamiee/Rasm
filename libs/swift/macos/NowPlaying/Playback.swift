public import Foundation
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Playback: Equatable, Sendable {
    @MemberwiseInit(.public) public struct Position: Equatable, Sendable {
        public let seconds: TimeInterval
        public let date: Date
        public let rate: Double

        public func seconds(at now: Date) -> TimeInterval { max(0, seconds + rate * now.timeIntervalSince(date)) }
    }

    public let application: String
    public let title: String
    public var artist: String? = nil
    public var album: String? = nil
    public var artwork: Data? = nil
    public var duration: TimeInterval? = nil
    public var position: Position? = nil
    public var isPlaying: Bool = false

    public func elapsed(at now: Date) -> TimeInterval? { position.map { position in min(position.seconds(at: now), duration ?? .infinity) } }
}
