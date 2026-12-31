internal import CustomDump
internal import Foundation
internal import TestSupport
internal import Testing

@testable internal import Search

// --- [TESTS] ---------------------------------------------------------------------------

struct NSRegularExpressionTests {
    @Test(arguments: ["(a+)+$", "(a|aa)+$", "(.*)*b"]) func aPatternThatTriesEveryWayToMatchEndsAtItsLimit(pattern: String) async {
        await #expect(processExitsWith: .success) { [pattern] in
            try await Watchdog(limit: .seconds(5)).run("The search") {
                let text = String(repeating: "a", count: 64) + "!"
                let search = try NSRegularExpression(pattern: pattern).matches(in: text, range: NSRange(text.startIndex..., in: text), within: .milliseconds(100))
                #expect(!search.isComplete)
            }
        }
    }

    @Test func aSearchKeepsPrefixOnLimitAndStopsWhenCancelled() async {
        await #expect(processExitsWith: .success) {
            try await Watchdog(limit: .seconds(5)).run("The search") {
                let text = "ab" + String(repeating: "a", count: 64) + "!"
                let partial = try NSRegularExpression(pattern: "ab|(a+)+$").matches(in: text, range: NSRange(text.startIndex..., in: text), within: .milliseconds(100))
                expectNoDifference(partial.found.map(\.range), [NSRange(location: 0, length: 2)])
                #expect(!partial.isComplete)
                let cancelled = try await Task {
                    Task.cancelCurrent()
                    return try NSRegularExpression(pattern: "(a+)+$").matches(in: text, range: NSRange(text.startIndex..., in: text), within: .seconds(60)).isComplete
                }.value
                #expect(!cancelled)
            }
        }
    }

    @Test func searchesOrderedRangesStopsAtDeadlineAndHonorsBounds() throws {
        let text = "😀ab ab"
        let regex = try NSRegularExpression(pattern: "(a)b")
        let clock = HeldClock()
        let ranges = [NSRange(location: 5, length: 2), NSRange(location: 2, length: 2)]
        let full = regex.matches(in: text, ranges: ranges, until: clock.now.advanced(by: .seconds(5)), clock: clock)
        expectNoDifference(full.found.map(\.range), ranges)
        expectNoDifference(full.found.map { $0.range(at: 1) }, [NSRange(location: 5, length: 1), NSRange(location: 2, length: 1)])
        #expect(full.isComplete)

        let deadline = clock.now.advanced(by: .seconds(1))
        let advancing = ranges.enumerated().lazy.map { index, range in
            clock.advance(by: .seconds(index))
            return range
        }
        let stopped = regex.matches(in: text, ranges: advancing, until: deadline, clock: clock)
        expectNoDifference(stopped.found.map { $0.range(at: 1) }, [NSRange(location: 5, length: 1)])
        #expect(!stopped.isComplete)

        let later = clock.now.advanced(by: .seconds(5))
        let slice = NSRange(location: 1, length: 2)
        let lookaround = try NSRegularExpression(pattern: "(?<=x)ab(?=z)")
        #expect(lookaround.containsMatch(in: "xabz", options: [.withTransparentBounds, .withoutAnchoringBounds], range: slice, until: later, clock: clock) == true)
        #expect(lookaround.containsMatch(in: "xabz", options: [], range: slice, until: later, clock: clock) == false)
        let anchored = try NSRegularExpression(pattern: "^ab$")
        #expect(anchored.containsMatch(in: "xabz", options: [.withTransparentBounds, .withoutAnchoringBounds], range: slice, until: later, clock: clock) == false)
        #expect(anchored.containsMatch(in: "xabz", range: slice, until: clock.now, clock: clock) == nil)
    }

    @Test(arguments: [(-1, 1), (1, -1), (NSNotFound, 0), (2, Int.max), (Int.max - 1, 4), (3, 2)]) func aMalformedRangeStopsAtTheLastCompletedSearch(location: Int, length: Int) throws {
        let clock = HeldClock()
        let slice = NSRange(location: 1, length: 2)
        let regex = try NSRegularExpression(pattern: "ab")
        let ranges = [slice, NSRange(location: location, length: length), slice]
        let malformed = regex.matches(in: "xabz", ranges: ranges, until: clock.now.advanced(by: .seconds(1)), clock: clock)
        expectNoDifference(malformed.found.map(\.range), [slice])
        #expect(!malformed.isComplete)
    }

    @Test func readsZeroWidthHitsAtBothEdgesOfARangeEachTimeItIsStated() throws {
        let (regex, clock) = (try NSRegularExpression(pattern: "x*"), HeldClock())
        let range = NSRange(location: 1, length: 1)
        let search = regex.matches(in: "abc", ranges: [range, range], until: clock.now.advanced(by: .seconds(1)), clock: clock)
        expectNoDifference(search.found.map(\.range), [1, 2, 1, 2].map { location in NSRange(location: location, length: 0) })
        #expect(search.isComplete)
        let none = regex.matches(in: "abc", ranges: [], until: clock.now, clock: clock)
        #expect(none.found.isEmpty)
        #expect(none.isComplete)
    }

    @Test(
        arguments: [(nil, true, [], false), (nil, false, .progress, false), (nil, false, .completed, true), (nil, false, [.completed, .internalError], false), (false, false, .completed, false)]
            as [(Bool?, Bool, NSRegularExpression.MatchingFlags, Bool)]) func anInterruptedSearchIsWholeOnlyIfItHadCompleted(
            previous: Bool?, isHit: Bool, flags: NSRegularExpression.MatchingFlags, isWhole: Bool
        ) throws
    {
        let range = NSRange(location: 0, length: 1)
        let match = try isHit ? NSRegularExpression(pattern: "a").firstMatch(in: "a", range: range) : nil
        var accepted = 0
        let status = NSRegularExpression.status(
            previous, match: match, flags: flags, in: range, canContinue: { false },
            accept: { _ in
                accepted += 1
                return true
            })
        #expect((status, accepted) == (isWhole, isHit ? 1 : 0))
    }
}
