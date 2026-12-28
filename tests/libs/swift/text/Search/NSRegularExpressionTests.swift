internal import CustomDump
internal import Foundation
internal import Search
internal import TestSupport
internal import Testing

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

    @Test func aSearchKeepsWhatItFoundBeforeItsLimit() async {
        await #expect(processExitsWith: .success) {
            try await Watchdog(limit: .seconds(5)).run("The search") {
                let text = "ab" + String(repeating: "a", count: 64) + "!"
                let search = try NSRegularExpression(pattern: "ab|(a+)+$").matches(in: text, range: NSRange(text.startIndex..., in: text), within: .milliseconds(100))
                expectNoDifference(search.found.map(\.range), [NSRange(location: 0, length: 2)])
                #expect(!search.isComplete)
            }
        }
    }

    @Test func aCancelledSearchEndsAtOnce() async {
        await #expect(processExitsWith: .success) {
            try await Watchdog(limit: .seconds(5)).run("The search") {
                let text = String(repeating: "a", count: 64) + "!"
                let isComplete = try await Task {
                    unsafe withUnsafeCurrentTask { task in unsafe task?.cancel() }
                    return try NSRegularExpression(pattern: "(a+)+$").matches(in: text, range: NSRange(text.startIndex..., in: text), within: .seconds(60)).isComplete
                }.value
                #expect(!isComplete)
            }
        }
    }

    @Test(arguments: [(.seconds(5), [NSRange(location: 0, length: 3), NSRange(location: 4, length: 2), NSRange(location: 9, length: 4)]), (.zero, [])] as [(Duration, [NSRange])])
    func aSearchFindsPlacesUpToItsDeadline(limit: Duration, expected: [NSRange]) throws {
        let clock = ContinuousClock()
        let text = "aab ab b aaab"
        let search = try NSRegularExpression(pattern: "(a+)b").matches(in: text, range: NSRange(text.startIndex..., in: text), until: clock.now.advanced(by: limit), clock: clock)
        expectNoDifference(search.found.map(\.range), expected)
        #expect(search.isComplete == (limit > .zero))
    }
}
