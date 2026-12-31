internal import CasePathsCore
internal import CustomDump
internal import Foundation
internal import TestSupport
internal import Testing
internal import WindowControl

// --- [TESTS] ---------------------------------------------------------------------------

struct WindowRuleTests {
    @Test func aRuleWhosePatternTriesEveryWayToMatchATitleLeavesItAlone() async {
        await #expect(processExitsWith: .success) {
            await Watchdog(limit: .seconds(5)).run("The rule") {
                let rule = WindowRule(outcome: WindowRuleOutcome(), titlePattern: RulePattern(rawValue: "(a+)+$"))
                #expect(!rule.matches(RuleTarget(appBundleID: "com.example.editor", title: String(repeating: "a", count: 64) + "!")))
            }
        }
    }

    @Test(
        arguments: [
            (RuleTarget(appBundleID: "app", title: "Report 82", role: "AXWindow"), [1, 3]), (RuleTarget(appBundleID: "app", title: "My Report 82", role: "AXWindow"), [3]),
            (RuleTarget(appBundleID: "app", title: "Report 82"), [3]), (RuleTarget(appBundleID: "excluded", title: "Report 82", role: "AXWindow"), [])
        ] as [(RuleTarget, [Int])]) func aWindowTakesEachRuleAllOfWhosePatternsItMeets(target: RuleTarget, zones: [Int])
    {
        let report = WindowRule(outcome: WindowRuleOutcome(zoneIndex: 1), titlePattern: RulePattern(rawValue: #"^Report \d+$"#), rolePattern: RulePattern(rawValue: "^AXWindow$"))
        let matcher = RuleMatcher(rules: [report, WindowRule(outcome: WindowRuleOutcome(zoneIndex: 3))], excludedApps: ["excluded"])
        expectNoDifference(matcher.matching(target).compactMap(\.outcome.zoneIndex), zones)
    }

    @Test(arguments: [("^Document$", nil), ("[", "titlePattern")] as [(String, String?)]) func aRuleWithABrokenPatternIsRefusedAndNeverTakesEveryWindow(pattern: String, fault: String?) {
        let stored = #"{"id":"CAFECAFE-0000-4000-8000-000000000001","titlePattern":"\#(pattern)","outcome":{"isOneShot":false}}"#
        let decoded = Result { try JSONDecoder().decode(WindowRule.self, from: Data(stored.utf8)) }
        expectNoDifference((decoded[case: \.failure] as? DecodingError)?.field, fault)
    }

    @Test(arguments: [(nil, 1), ("b", 1), ("aa", 0), ("aaa", 0), (String(repeating: "a", count: 64) + "!", 0)] as [(String?, Int)]) func aRuleActsWhenATitleComesToMatchAndOnlyThen(
        former: String?, count: Int
    ) {
        let matcher = RuleMatcher(rules: [WindowRule(outcome: WindowRuleOutcome(), titlePattern: RulePattern(rawValue: "^(a+)+$"))])
        let previous = former.map { title in RuleTarget(appBundleID: "app", title: title) }
        expectNoDifference(matcher.matching(RuleTarget(appBundleID: "app", title: "aaa"), since: previous).count, count)
    }

    // --- [SPELLING]

    @Test func patternsAndTargetsDifferByTheirBytes() throws {
        let (composed, decomposed) = ("é", "e\u{301}")
        let patterns = try [composed, decomposed].map { text in try #require(RulePattern(rawValue: text)) }
        #expect(patterns[0] != patterns[1])
        let spelled = { (text: String) in
            [
                RuleTarget(appBundleID: text, title: "a", role: "a", subrole: "a"), RuleTarget(appBundleID: "a", title: text, role: "a", subrole: "a"),
                RuleTarget(appBundleID: "a", title: "a", role: text, subrole: "a"), RuleTarget(appBundleID: "a", title: "a", role: "a", subrole: text)
            ]
        }
        let targets = spelled(composed) + spelled(decomposed) + ([nil, ""] as [String?]).map { role in RuleTarget(appBundleID: "a", title: "a", role: role) }
        expectNoDifference(Set(targets).count, 10)
        expectNoDifference(Set(patterns).count, 2)
    }

    @Test func aTitleRespelledWithOtherBytesComesToMatch() {
        let matcher = RuleMatcher(rules: [WindowRule(outcome: WindowRuleOutcome(), titlePattern: RulePattern(rawValue: "^é$"))])
        let (former, current) = (RuleTarget(appBundleID: "app", title: "e\u{301}"), RuleTarget(appBundleID: "app", title: "é"))
        expectNoDifference([former, current].map { previous in matcher.matching(current, since: previous).count }, [1, 0])
    }
}
