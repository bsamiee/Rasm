public import Foundation

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSRegularExpression {
    public func matches(
        in text: String, options: MatchingOptions = [], range: NSRange, within limit: Duration, clock: some Clock<Duration> = ContinuousClock()
    ) -> (found: [NSTextCheckingResult], isComplete: Bool) { matches(in: text, options: options, range: range, until: clock.now.advanced(by: limit), clock: clock) }

    public func matches<Timing: Clock<Duration>>(
        in text: String, options: MatchingOptions = [], range: NSRange, until deadline: Timing.Instant, clock: Timing
    ) -> (found: [NSTextCheckingResult], isComplete: Bool) {
        var canContinue: Bool { !Task.isCancelled && clock.now < deadline }
        func collect() -> ([NSTextCheckingResult], Bool) {
            var (found, isComplete): ([NSTextCheckingResult], Bool) = ([], false)
            unsafe enumerateMatches(in: text, options: options.union([.reportProgress, .reportCompletion]), range: range) { match, flags, stop in
                switch match {
                case _ where flags.contains(.internalError) || !canContinue: unsafe stop.pointee = true
                case let match?: found.append(match)
                case nil: isComplete = flags.contains(.completed)
                }
            }
            return (found, isComplete)
        }
        return switch canContinue {
        case true: collect()
        case false: ([], false)
        }
    }
}
