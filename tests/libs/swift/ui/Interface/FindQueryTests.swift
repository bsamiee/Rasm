internal import AppKit
internal import CasePathsCore
internal import CustomDump
internal import Foundation
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct FindQueryTests {
    private let endless = String(repeating: "a", count: 64) + "!"

    @Test(.timeLimit(.minutes(1))) func aPatternThatNeverFinishesEndsAtItsLimitWithAnError() {
        var query = FindQuery(pattern: "(a+)+$", options: [.regularExpression], timeLimit: .seconds(4))
        query.search(endless, clock: HeldClock(readStep: .seconds(1)))
        #expect(query.patternError?.is(\.slowPattern) ?? false)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [FindQuery.Replacement.all, .active]) func anUnfinishedSearchReplacesNothing(scope: FindQuery.Replacement) {
        let source = "b " + endless
        var text = source
        let clock = HeldClock(readStep: .seconds(1))
        var query = FindQuery(pattern: "b|(a+)+$", replacement: "c", options: [.regularExpression], timeLimit: .seconds(4))
        query.search(text, clock: clock)
        expectNoDifference(query.matches, [NSRange(0..<1)])
        #expect(query.patternError?.is(\.slowPattern) == true)
        let edits = query.replace(in: &text, scope: scope, clock: clock)
        expectNoDifference(edits.count, 0)
        expectNoDifference(text, source)
    }

    @Test @MainActor func aSearchStartsFromTheLastOneSharedAndAPrivateOneStaysOut() {
        let name = NSPasteboard.Name(UUID().uuidString)
        defer { NSPasteboard(name: name).releaseGlobally() }
        FindQuery(pattern: "needle", pasteboard: name).sharePattern()
        FindQuery(pattern: "secret", pasteboard: nil).sharePattern()
        FindQuery(pattern: "", pasteboard: name).sharePattern()
        let started = [FindQuery(pasteboard: name), FindQuery(pattern: "mine", pasteboard: name), FindQuery(pasteboard: nil)].map { query in
            var query = query
            query.adoptSharedPattern()
            return query.pattern
        }
        expectNoDifference(started, ["needle", "mine", ""])
    }

    @Test func aRaisedLimitSearchesAgain() {
        var query = FindQuery(pattern: "foo", timeLimit: .zero)
        let clock = HeldClock()
        query.search("foo foo", clock: clock)
        #expect(query.patternError?.is(\.slowPattern) ?? false)
        query.timeLimit = .seconds(10)
        query.search("foo foo", clock: clock)
        expectNoDifference(query.patternError?.localizedDescription, nil)
        expectNoDifference(query.matches.count, 2)
    }

    @Test func theActiveMatchIsReplacedWithItsOwnGroups() {
        var text = "v1 v23 v4"
        var query = FindQuery(pattern: "v(\\d+)", replacement: "r$1", options: [.regularExpression])
        query.search(text)
        query.step(by: 1)
        query.step(by: 1)
        let edits = query.replace(in: &text)
        expectNoDifference(edits.count, 1)
        expectNoDifference(text, "v1 r23 v4")
    }
}
