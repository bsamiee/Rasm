private import Algorithms
public import Foundation

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSRegularExpression {
    public enum MatchingOutcome: Equatable, Sendable {
        case completed
        case stopped
        case cancelled
        case timedOut
        case invalidRange(NSRange)
        case internalError
        case missingCompletion
    }

    public func matches(
        in text: String, options: MatchingOptions = [], range: NSRange? = nil, within limit: Duration, clock: some Clock<Duration> = ContinuousClock()
    ) -> (found: [NSTextCheckingResult], isComplete: Bool) { matches(in: text, options: options, range: range, until: clock.now.advanced(by: limit), clock: clock) }

    public func matches<Timing: Clock<Duration>>(
        in text: String, options: MatchingOptions = [], range: NSRange? = nil, until deadline: Timing.Instant, clock: Timing
    ) -> (found: [NSTextCheckingResult], isComplete: Bool) { matches(in: text, options: options, ranges: range.map(CollectionOfOne.init), until: deadline, clock: clock) }

    public func matches<Timing: Clock<Duration>>(
        in text: String, options: MatchingOptions = [], ranges: (some Sequence<NSRange>)?, until deadline: Timing.Instant, clock: Timing
    ) -> (found: [NSTextCheckingResult], isComplete: Bool) {
        var found: [NSTextCheckingResult] = []
        let outcome = enumerateMatches(in: text, options: options, ranges: ranges, until: deadline, clock: clock) { match in
            found.append(match)
            return true
        }
        return (found, outcome == .completed)
    }

    public func containsMatch(in text: String, options: MatchingOptions = [], range: NSRange? = nil, within limit: Duration, clock: some Clock<Duration> = ContinuousClock()) -> Bool? {
        containsMatch(in: text, options: options, range: range, until: clock.now.advanced(by: limit), clock: clock)
    }

    public func containsMatch<Timing: Clock<Duration>>(in text: String, options: MatchingOptions = [], range: NSRange? = nil, until deadline: Timing.Instant, clock: Timing) -> Bool? {
        switch enumerateMatches(in: text, options: options, ranges: range.map(CollectionOfOne.init), until: deadline, clock: clock, using: { _ in false }) {
        case .stopped: true
        case .completed: false
        case .cancelled, .timedOut, .invalidRange, .internalError, .missingCompletion: nil
        }
    }

    public func enumerateMatches<Timing: Clock<Duration>>(
        in text: String, options: MatchingOptions = [], ranges: (some Sequence<NSRange>)? = [NSRange]?.none, until deadline: Timing.Instant, clock: Timing,
        using shouldContinue: (NSTextCheckingResult) -> Bool
    ) -> MatchingOutcome {
        let options = options.union([.reportProgress, .reportCompletion])
        lazy var source = text as NSString
        lazy var document = NSRange(0..<source.length)
        var interruption: MatchingOutcome? { Task.isCancelled ? .cancelled : clock.now < deadline ? nil : .timedOut }
        func isScalarBoundary(_ offset: Int) -> Bool { offset == document.lowerBound || offset == document.upperBound || !UTF16.isTrailSurrogate(source.character(at: offset)) }
        func scan(_ range: NSRange) -> MatchingOutcome? {
            var terminal: MatchingOutcome?
            func halt(_ outcome: MatchingOutcome) -> Bool {
                terminal = outcome
                return false
            }
            unsafe enumerateMatches(in: text, options: options, range: range) { match, flags, stop in
                let complete = Self.status(
                    terminal.map { $0 == .completed }, match: match, flags: flags, in: range, canContinue: { interruption.map(halt) ?? true }, accept: { shouldContinue($0) || halt(.stopped) })
                switch complete {
                case nil: break
                case true?: terminal = .completed
                case false?:
                    terminal = terminal ?? .internalError
                    unsafe stop.pointee = true
                }
            }
            return terminal == .completed ? nil : terminal ?? .missingCompletion
        }
        func search(_ range: NSRange) -> MatchingOutcome? {
            let valid = document.contains(range) && isScalarBoundary(range.lowerBound) && (range.length == 0 || isScalarBoundary(range.upperBound))
            return valid ? scan(range) : .invalidRange(range)
        }
        return switch ranges {
        case nil: interruption ?? scan(document) ?? .completed
        case let ranges?: ranges.firstNonNil { interruption ?? search($0) } ?? .completed
        }
    }

    static func status(_ previous: Bool?, match: NSTextCheckingResult?, flags: MatchingFlags, in bounds: NSRange, canContinue: () -> Bool, accept: (NSTextCheckingResult) -> Bool) -> Bool? {
        switch match {
        case _ where previous != nil: previous
        case _ where flags.contains(.internalError): false
        case nil where flags.contains(.completed): true
        case let hit? where bounds.contains(hit.range) && !accept(hit): false
        default: canContinue() ? nil : false
        }
    }
}

extension NSRange {
    fileprivate func contains(_ other: NSRange) -> Bool {
        let valid = location >= 0 && other.location >= location && other.location != NSNotFound && other.length >= 0 && other.length <= length
        return valid && other.location - location <= length - other.length
    }
}
