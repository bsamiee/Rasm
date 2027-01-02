private import Algorithms
private import AsyncAlgorithms
private import Concurrency
private import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public struct InputRecording<Event: Sendable>: Sendable {
    public struct Sample: Sendable {
        public let offset: Duration
        public let event: Event
    }

    public let samples: [Sample]
    public var duration: Duration { samples.last?.offset ?? .zero }

    public init(_ events: some Sequence<Event>, startingAt origin: Duration? = nil, time: (Event) -> Duration) throws(InputCapture.Failure) {
        try self.init(events.map { (time($0), $0) }, startingAt: origin)
    }

    init(_ timed: [(Duration, Event)], startingAt origin: Duration? = nil) throws(InputCapture.Failure) {
        let first = try InputCapture.Failure.require(timed.first?.0, or: .noEvents)
        let start = origin ?? first
        try InputCapture.Failure.require(first >= start && timed.lazy.map(\.0).adjacentPairs().allSatisfy(<=), .unordered)
        samples = try timed.map { instant, event throws(InputCapture.Failure) in
            let (delta, overflow) = instant.attoseconds.subtractingReportingOverflow(start.attoseconds)
            try InputCapture.Failure.require(!overflow, .unordered)
            return Sample(offset: .init(attoseconds: delta), event: event)
        }
    }

    public func play<C: Clock<Duration>>(clock: C, tolerance: Duration = .zero, _ deliver: (Event, C.Instant) async throws(any Error) -> Void) async throws(any Error) -> Duration {
        let start = clock.now
        try await samples.async.forEach { sample async throws(any Error) in
            try await InputRoute.pace(clock, until: start.advanced(by: sample.offset), tolerance: tolerance)
            try Task.checkCancellation()
            try await deliver(sample.event, clock.now)
        }
        return start.duration(to: clock.now)
    }
}
