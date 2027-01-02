internal import CoreGraphics
internal import Encoding
internal import Foundation
internal import InputMapping
internal import Keyboard
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct MacroTests {
    @Test func playbackEvaluatesTheRuleBindingAndOutputConditionsSeparately() async throws {
        let output = TriggerBinding<String>.Output(action: "Key", condition: .fingers(3))
        let binding = TriggerBinding(trigger: .keyCode(7), condition: .display(2), outputs: [output])
        let rule = MappingRule(condition: .application("Editor"), bindings: [binding])
        let sources = Macro<String, Bool>.Sources(RuleSnapshot(rules: [rule], timing: .init()))
        let macro = Macro<String, Bool>(name: "Conditional", retrigger: false, steps: try #require(sources.recording(for: [binding.id])).steps())
        var conditions: [RuleCondition] = []
        try await macro.play(
            reference: { _ in nil }, resolve: { _ in nil },
            matches: { condition in
                conditions.append(condition)
                return condition != .fingers(3)
            }, failure: { $0 }, emit: { _, _ throws(Macro<String, Bool>.PlaybackError) in Issue.record("The output condition failed") })
        #expect(conditions == [.application("Editor"), .display(2), .fingers(3)])
    }

    @Test func recordingKeepsHoldsAndOnlyTheSilenceBetweenOutputs() {
        let press = UUID()
        let key = TriggerBinding<String>.Output(action: "Key")
        let events = [PhysicalEvent.Edge.down, .up, .pulse].enumerated().map { index, edge in
            let event = PhysicalEvent(trigger: .keyCode(7), edge: edge, timestamp: .seconds(index))
            return InputRouter<String>.Decision(event: event, target: .underPointer, route: .consume, emissions: [InputRouter<String>.Emission(output: key, edge: edge, press: press)])
        }
        let steps = Macro<String, Bool>.recording(events)
        #expect(steps.count == 3)
        #expect(steps.first?.known.operation == .action(TriggerBinding<String>.Output(id: key.id, action: "Key", hold: .seconds(1)), target: .underPointer))
        #expect(steps.dropFirst().first?.known.operation == .wait(.seconds(1)))
    }

    @Test func nestedPlaybackInheritsTargetsAndModifiersAndRepeatsInOrder() async throws {
        let child = Macro<String, Bool>(
            name: "Child", retrigger: true, steps: [JSONDocument(.init(operation: .times(2, [JSONDocument(.init(operation: .action(.init(action: "Key", flags: .maskShift))))])))])
        let parent = Macro<String, Bool>(name: "Parent", retrigger: false, steps: [JSONDocument(.init(operation: .action(.init(action: "Call"), target: .underPointer)))])
        var outputs: [String] = []
        try await parent.play(
            flags: .maskCommand, reference: { $0 == "Call" ? child.id : nil }, resolve: { $0 == child.id ? child : nil }, matches: { _ in true }, failure: { $0 },
            emit: { output, target throws(Macro<String, Bool>.PlaybackError) in
                #expect(output.modifiers == [.command, .shift])
                #expect(target == .underPointer)
                outputs.append(output.action)
            })
        #expect(outputs == ["Key", "Key"])
        #expect(Macro<String, Bool>.callers(of: child.id, in: [parent, child]) { $0 == "Call" ? child.id : nil } == [parent.id, child.id])
    }

    @Test func aCycleIsRejectedBeforeEmittingItsReference() async {
        let macro = Macro<Int, Bool>(name: "Loop", retrigger: false, steps: [JSONDocument(.init(operation: .action(.init(action: 0))))])
        await #expect(throws: Macro<Int, Bool>.PlaybackError.recursion(macro.id)) {
            try await macro.play(
                reference: { _ in macro.id }, resolve: { _ in macro }, matches: { _ in true }, failure: { $0 },
                emit: { _, _ throws(Macro<Int, Bool>.PlaybackError) in Issue.record("Unexpected output") })
        }
    }
}
