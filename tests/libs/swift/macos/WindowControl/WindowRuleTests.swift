internal import Foundation
internal import TestSupport
internal import Testing
internal import WindowControl

// --- [TESTS] ---------------------------------------------------------------------------

struct WindowRuleTests {
    @Test func aRuleWhosePatternTriesEveryWayToMatchATitleLeavesItAlone() async {
        await #expect(processExitsWith: .success) {
            try await Watchdog(limit: .seconds(5)).run("The rule") {
                let rule = WindowRule(outcome: WindowRuleOutcome(), titlePattern: try #require(RulePattern(rawValue: "(a+)+$")))
                #expect(!rule.matches(RuleTarget(appBundleID: "com.example.editor", title: String(repeating: "a", count: 64) + "!")))
            }
        }
    }

    @Test(arguments: [("Untitled 2", true), ("My Untitled", false), ("Notes", false)]) func aRuleTakesTheTitlesItsPatternDescribes(title: String, isTaken: Bool) throws {
        let rule = WindowRule(outcome: WindowRuleOutcome(), appBundlePattern: try #require(RulePattern(rawValue: "editor$")), titlePattern: try #require(RulePattern(rawValue: #"^Untitled\b"#)))
        #expect(rule.matches(RuleTarget(appBundleID: "com.example.editor", title: title)) == isTaken)
        #expect(!rule.matches(RuleTarget(appBundleID: "com.example.viewer", title: title)))
    }
}
