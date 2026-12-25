public import Foundation
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public struct FramePacing: Equatable, Sendable {
    @MemberwiseInit(.public) public struct Limits: Hashable, Sendable {
        public var share: Double = 0.8
        public var slowestRate: Double = 10
        public var overruns: Int = 3
        public var spareFrames: Int = 60
        public var rest: TimeInterval = 1
        public var longestRest: TimeInterval = 60
    }

    public let limits: Limits
    public private(set) var interval: TimeInterval
    public private(set) var divisor = 1
    public private(set) var resumes: TimeInterval = 0
    private var overruns = 0
    private var spares = 0
    private var rests = 0

    public init(limits: Limits = .init(), interval: TimeInterval = 1.0 / 60) { (self.limits, self.interval) = (limits, max(interval, 1.0 / 1000)) }

    public var frameInterval: TimeInterval { interval * Double(divisor) }

    private var slowest: Int { Int(max(1, 1 / (max(limits.slowestRate, 0.1) * interval))) }

    public func framesInFlight(of depth: Int) -> Int { divisor > 1 ? 1 : max(1, depth - overruns) }

    public mutating func target(_ interval: TimeInterval) {
        let next = Self(limits: limits, interval: interval)
        self = next.interval == self.interval ? self : next
    }

    public mutating func record(_ duration: TimeInterval, at now: TimeInterval) {
        let needed = Int(min(max(1, (duration / (min(max(limits.share, 0.1), 1) * interval)).rounded(.up)), Double(slowest + 1)))
        overruns = needed > divisor ? overruns + 1 : 0
        spares = needed < divisor ? spares + 1 : 0
        rests = needed > slowest ? rests : 0
        switch (overruns, spares) {
        case (limits.overruns..., _) where needed > slowest: rest(at: now)
        case (limits.overruns..., _): (divisor, overruns) = (needed, 0)
        case (_, limits.spareFrames...): (divisor, spares) = (divisor - 1, 0)
        default: ()
        }
    }

    public mutating func rest(at now: TimeInterval) {
        switch now < resumes {
        case true: ()
        case false:
            resumes = now + min(limits.rest * exp2(Double(rests)), limits.longestRest)
            (divisor, overruns, rests) = (slowest, limits.overruns - 1, min(rests + 1, 16))
        }
    }

    public func admits(_ presentation: TimeInterval, after last: TimeInterval?) -> Bool {
        presentation >= resumes && (divisor == 1 || last.map { last in presentation - last >= frameInterval - interval / 2 } ?? true)
    }
}
