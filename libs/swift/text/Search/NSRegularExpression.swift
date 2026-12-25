public import Foundation

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSRegularExpression {
    public func matches(
        in text: String, options: MatchingOptions = [], range: NSRange, within limit: Duration, clock: some Clock<Duration> = ContinuousClock()
    ) -> (found: [NSTextCheckingResult], isComplete: Bool) {
        let deadline = clock.now.advanced(by: limit)
        var (found, isComplete): ([NSTextCheckingResult], Bool) = ([], true)
        unsafe enumerateMatches(in: text, options: options.union(.reportProgress), range: range) { match, _, stop in
            found += [match].compactMap(\.self)
            isComplete = isComplete && !Task.isCancelled && clock.now < deadline
            unsafe stop.pointee = ObjCBool(!isComplete)
        }
        return (found, isComplete)
    }
}
