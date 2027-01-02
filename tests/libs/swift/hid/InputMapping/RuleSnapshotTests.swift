internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import InputMapping

// --- [TESTS] ---------------------------------------------------------------------------

struct RuleSnapshotTests {
    private static let bindings = ["a", "b", "c", "d"].map { binding(.a, [output(.pressed, $0)]) }
    private static let first = MappingRule(name: "first", bindings: Array(bindings[..<2]))
    private static let second = MappingRule(name: "second", bindings: Array(bindings[2...]))
    private static let snapshot = RuleSnapshot(rules: [first, second], timing: .scripted)

    private static func layout(_ snapshot: RuleSnapshot<String>) -> [[String]] { snapshot.rules.map { rule in rule.bindings.flatMap(\.outputs).map(\.action) } }

    @Test func aBindingIsReadReplacedAndRemovedByItsIdentifier() {
        var edited = Self.snapshot
        let found = edited[binding: Self.bindings[2].id]
        edited[binding: Self.bindings[2].id] = binding(.b, [output(.pressed, "changed")])
        edited[binding: Self.bindings[0].id] = nil
        edited[binding: UUID()] = binding(.c, [output(.pressed, "stray")])
        expectNoDifference(found, Self.bindings[2])
        expectNoDifference(Self.snapshot[binding: UUID()], nil)
        expectNoDifference(Self.layout(edited), [["b"], ["changed", "d"]])
    }

    @Test func aRuleIsReadReplacedAppendedAndRemovedByItsIdentifier() {
        var edited = Self.snapshot
        let added = MappingRule<String>(name: "third")
        edited[rule: Self.first.id]?.name = "renamed"
        edited[rule: added.id] = added
        edited[rule: Self.second.id] = nil
        expectNoDifference(edited.rules.map(\.name), ["renamed", "third"])
        expectNoDifference(Self.snapshot[rule: Self.second.id], Self.second)
    }

    @Test(arguments: [(0, Optional(2), 1, [["b"], ["a", "c", "d"]]), (3, nil, 0, [["a", "b", "d"], ["c"]]), (1, 0, 0, [["b", "a"], ["c", "d"]]), (2, nil, 1, [["a", "b"], ["d", "c"]])])
    func aBindingMovesBeforeAnotherOrToTheEndOfARule(moved: Int, before: Int?, rule: Int, layout: [[String]]) {
        var edited = Self.snapshot
        edited.move(Self.bindings[moved].id, before: before.map { Self.bindings[$0].id }, in: edited.rules[rule].id)
        expectNoDifference(Self.layout(edited), layout)
    }

    @Test func aMoveNamingNoBindingOrRuleChangesNothing() {
        var edited = Self.snapshot
        edited.move(UUID(), before: nil, in: Self.first.id)
        edited.move(Self.bindings[0].id, before: nil, in: UUID())
        expectNoDifference(edited, Self.snapshot)
    }

    @Test func aBindingJoinsItsRuleANewRuleOrIsRefusedForAMissingOne() throws {
        var edited = Self.snapshot
        let missing = UUID()
        try edited.insert(binding(.b, [output(.pressed, "e")]), into: Self.first.id)
        try edited.insert(binding(.b, [output(.pressed, "f")]))
        #expect(throws: InputMappingError.missingRule(missing)) { try edited.insert(binding(.b, [output(.pressed, "g")]), into: missing) }
        expectNoDifference(Self.layout(edited), [["a", "b", "e"], ["c", "d"], ["f"]])
    }

    @Test func aBindingJoinsTheEnabledRuleOfItsConditionOrOpensOne() {
        var edited = Self.snapshot
        let scoped = RuleCondition.application("app.example")
        edited[rule: Self.second.id]?.condition = scoped
        edited[rule: Self.second.id]?.enabled = false
        edited.insert(binding(.b, [output(.pressed, "e")]), under: scoped, named: "example")
        edited.insert(binding(.b, [output(.pressed, "f")]), under: scoped, named: "ignored")
        edited.insert(binding(.b, [output(.pressed, "g")]), under: .always)
        expectNoDifference(Self.layout(edited), [["a", "b", "g"], ["c", "d"], ["e", "f"]])
        expectNoDifference(edited.rules.map(\.name), ["first", "second", "example"])
        expectNoDifference(edited.rules.map(\.condition), [.always, scoped, scoped])
    }

    @Test(arguments: BindingTiming.Threshold.allCases) func aThresholdReadsAndWritesItsFieldAndKeepsItAMeasure(threshold: BindingTiming.Threshold) {
        var timing = BindingTiming()
        let initial = timing[threshold: threshold]
        timing[threshold: threshold] = .nan
        #expect(timing[threshold: threshold] == initial)
        timing[threshold: threshold] = initial + 7
        #expect(timing[threshold: threshold] == initial + 7)
        timing[threshold: threshold] = -1
        #expect(timing[threshold: threshold] == 0)
    }

    @Test(arguments: [
        (Trigger.chord([.a, .b]), [BindingPhase.pressed], [BindingTiming.Threshold.chord]), (.a, [.held, .alone, .held], [.longPress, .tapAlone]), (.a, [.left], [.dragDistance, .stepPause]),
        (.wheel(.vertical), [.up], [.stepPause]), (.sequence([.a, .a]), [.pressed], [.doublePress]), (.a, [.pressed], [])
    ]) func aBindingNamesTheThresholdsItsTriggerAndPhasesRead(trigger: Trigger, phases: [BindingPhase], thresholds: [BindingTiming.Threshold]) {
        expectNoDifference(binding(trigger, phases.map { output($0, "action") }).thresholds(under: .scripted), thresholds)
    }

    @Test func fieldsAnOlderReaderDoesNotKnowSurviveAnEdit() throws {
        let binding =
            #"{"id":"00000000-0000-0000-0000-000000000002","trigger":{"anyKey":{}},"enabled":true,"stage":"complexModifications","condition":{"all":{"_0":[]}},"#
            + #""disposition":"consume","target":"focused","requiredFlags":0,"allowedFlags":0,"outputs":[],"later":7}"#
        let rule = #"{"id":"00000000-0000-0000-0000-000000000001","name":"kept","enabled":true,"condition":{"all":{"_0":[]}},"bindings":[\#(binding)]}"#
        let stored = #"{"rules":[\#(rule)],"timing":{}}"#
        var snapshot = try JSONDecoder().decode(RuleSnapshot<String>.self, from: Data(stored.utf8))
        let id = try #require(snapshot.bindings.first { _ in true }?.id)
        snapshot[binding: id]?.enabled = false
        let written = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
        #expect(written.contains(#""later":7"#))
        #expect(snapshot[binding: id]?.enabled == false)
        expectNoDifference(snapshot.timing, BindingTiming())
    }
}
