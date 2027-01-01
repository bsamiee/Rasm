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
        public var presentationRetries: Int = 1
        public var refusedContents: Int = 2
        public var recoveries: Int = 3
    }

    public let limits: Limits
    public private(set) var interval: TimeInterval
    public private(set) var divisor = 1
    public private(set) var resumes: TimeInterval = 0
    private var overruns = 0
    private var spares = 0
    private var delay: TimeInterval

    public init(limits: Limits = .init(), interval: TimeInterval = 1.0 / 60) {
        let longest = max(0, limits.longestRest < Double(Int64.max) ? limits.longestRest : Limits().longestRest)
        let rest = min(max(0, limits.rest), longest)
        self.limits = Limits(
            share: min(max(0.1, limits.share), 1), slowestRate: max(0.1, limits.slowestRate), overruns: max(1, limits.overruns), spareFrames: max(1, limits.spareFrames), rest: rest,
            longestRest: longest, presentationRetries: min(max(0, limits.presentationRetries), .max - 1), refusedContents: max(1, limits.refusedContents), recoveries: max(0, limits.recoveries))
        self.interval = max(1.0 / 1000, interval.isFinite ? interval : 1 / self.limits.slowestRate)
        delay = rest
    }

    public var frameInterval: TimeInterval { interval * Double(divisor) }

    private var slowest: Int { Int(max(1, 1 / (limits.slowestRate * interval))) }

    public func framesInFlight(of depth: Int) -> Int { divisor > 1 || depth <= overruns ? 1 : depth - overruns }

    public mutating func target(_ interval: TimeInterval?, limits: Limits? = nil) {
        let next = Self(limits: limits ?? self.limits, interval: interval ?? self.interval)
        self = (next.interval, next.limits) == (self.interval, self.limits) ? self : next
    }

    public mutating func record(_ duration: TimeInterval, at now: TimeInterval) {
        let needed = Int(min(max(1, (duration / (limits.share * interval)).rounded(.up)), Double(slowest + 1)))
        overruns = needed > divisor ? overruns + 1 : 0
        spares = needed < divisor ? spares + 1 : 0
        delay = needed > slowest ? delay : limits.rest
        switch (overruns, spares) {
        case (limits.overruns..., _) where needed > slowest: rest(at: now)
        case (limits.overruns..., _): (divisor, overruns) = (needed, 0)
        case (_, limits.spareFrames...): (divisor, spares) = (divisor - 1, 0)
        default: ()
        }
    }

    public mutating func rest(at now: TimeInterval) {
        let next = (now + delay, slowest, limits.overruns - 1, 0, min(2 * delay, limits.longestRest))
        (resumes, divisor, overruns, spares, delay) = now >= resumes ? next : (resumes, divisor, overruns, spares, delay)
    }

    public func admits(_ presentation: TimeInterval, after last: TimeInterval?) -> Bool {
        presentation >= resumes && (divisor == 1 || last.map { last in presentation - last >= frameInterval - interval / 2 } ?? true)
    }
}
