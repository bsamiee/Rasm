public import Foundation

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSRegularExpression {
    public func matches(
        in text: String, options: MatchingOptions = [], range: NSRange, within limit: Duration, clock: some Clock<Duration> = ContinuousClock()
    ) -> (found: [NSTextCheckingResult], isComplete: Bool) { matches(in: text, options: options, range: range, until: clock.now.advanced(by: limit), clock: clock) }

    public func matches<Timing: Clock<Duration>>(
        in text: String, options: MatchingOptions = [], range: NSRange, until deadline: Timing.Instant, clock: Timing
    ) -> (found: [NSTextCheckingResult], isComplete: Bool) {
        matches(in: text, options: options, ranges: CollectionOfOne(range), until: deadline, clock: clock)
    }

    public func matches<Timing: Clock<Duration>>(
        in text: String, options: MatchingOptions = [], ranges: some Sequence<NSRange>, until deadline: Timing.Instant, clock: Timing
    ) -> (found: [NSTextCheckingResult], isComplete: Bool) {
        var found: [NSTextCheckingResult] = []
        let complete = enumerate(in: text, options: options, ranges: ranges, until: deadline, clock: clock) { match in
            found.append(match)
            return true
        }
        return (found, complete)
    }

    public func containsMatch<Timing: Clock<Duration>>(in text: String, options: MatchingOptions = [], range: NSRange, until deadline: Timing.Instant, clock: Timing) -> Bool? {
        var found = false
        let complete = enumerate(in: text, options: options, ranges: CollectionOfOne(range), until: deadline, clock: clock) { _ in
            found = true
            return false
        }
        return found || complete ? found : nil
    }

    private func enumerate<Timing: Clock<Duration>>(
        in text: String, options: MatchingOptions, ranges: some Sequence<NSRange>, until deadline: Timing.Instant, clock: Timing, accept: (NSTextCheckingResult) -> Bool
    ) -> Bool {
        let options = options.union([.reportProgress, .reportCompletion])
        var canContinue: Bool { !Task.isCancelled && clock.now < deadline }
        lazy var document = NSRange(location: 0, length: text.utf16.count)
        func isComplete(over range: NSRange) -> Bool {
            var result: Bool?
            unsafe enumerateMatches(in: text, options: options, range: range) { match, flags, stop in
                result = Self.status(result, match: match, flags: flags, in: range, canContinue: { canContinue }, accept: accept)
                unsafe stop.pointee = ObjCBool(result == false)
            }
            return result == true
        }
        return ranges.allSatisfy { range in canContinue && document.contains(range) && isComplete(over: range) }
    }

    static func status(
        _ previous: Bool?, match: NSTextCheckingResult?, flags: MatchingFlags, in bounds: NSRange, canContinue: () -> Bool, accept: (NSTextCheckingResult) -> Bool
    ) -> Bool? {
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
        let isBounded = other.location != NSNotFound && other.location >= location && other.length >= 0 && other.length <= length
        return isBounded && other.location - location <= length - other.length
    }
}
