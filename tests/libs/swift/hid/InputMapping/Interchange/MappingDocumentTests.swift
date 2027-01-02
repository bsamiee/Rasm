internal import Foundation
internal import InputMapping
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct MappingDocumentTests {
    @Test func aProfileKeepsSourceTextAndDistinguishesPulseLengthFromTheDeadline() throws {
        let source = Data(
            #"""
            {"profiles":[{"name":"Layers","selected":true,"complex_modifications":{
              // A profile deadline survives a sparse override.
              "parameters":{"basic.to_if_alone_timeout_milliseconds":750},
              "rules":[{"manipulators":[{"type":"basic","from":{"key_code":"f","modifiers":{"optional":["any"]}},
                "parameters":{"basic.to_if_held_down_threshold_milliseconds":220},
                "to":{"key_code":"left_gui"},"to_if_alone":[{"key_code":"escape","hold_down_milliseconds":45}]}]}]}}]}
            """#.utf8)
        let document = try MappingDocument(source)
        let profile = try #require(document.profiles.first)
        let rule = try #require(profile.snapshot.rules.first { $0.bindings.first?.stage == .complexModifications })
        let binding = try #require(rule.bindings.first)
        #expect(binding.trigger == .key(page: 7, usage: 9))
        #expect(binding.allowed == nil)
        #expect(binding[timing: profile.snapshot.timing].tapAlone == .milliseconds(750))
        #expect(binding[timing: profile.snapshot.timing].longPress == .milliseconds(220))
        #expect(binding.outputs.map(\.phase) == [.pressed, .alone])
        #expect(binding.outputs.last?.hold == .milliseconds(45))
        #expect(document.source == source)
        let exported = try MappingDocument(MappingDocument.encode(rule))
        #expect(exported.profiles.first?.snapshot.rules.first?.bindings.first?.outputs.map(\.action) == binding.outputs.map(\.action))
    }

    @Test func aMouseTransformAndOrderedAlternativesSurviveExport() throws {
        let source = Data(
            #"""
            {"description":"Pointer","manipulators":[
              {"type":"mouse_basic","swap":["wheels"],"flip":["x"],"discard":["vertical_wheel"],
               "conditions":[{"type":"variable_if","name":"mode","value":1}]},
              {"type":"basic","from":{"key_code":"a"},
               "to":[{"set_variable":{"name":"visits","value":2,"expression":"visits + 3"}},
                     {"mouse_key":{"x":128,"vertical_wheel":-64}}],
               "to_if_other_key_pressed":[{"other_keys":[{"key_code":"b"}],"to":[]},
                                          {"other_keys":[{"key_code":"b"}],"to":[{"key_code":"c"}]}]}
            ]}
            """#.utf8)
        let document = try MappingDocument(source)
        let rule = try #require(document.current?.snapshot.rules.first)
        let transform = KeyboardRemapper.MotionTransform(swapping: [.wheels], flipping: [.x], discarding: [.vertical])
        let formula = try RuleExpression("visits + 3")
        let assignment = VariableAssignment(name: "visits", down: .sequence([.set(2), .expression(formula)]))
        let actions: [MappingAction] = [.variable(assignment), .pointer(.init(movement: [1, 0], wheel: [0, -0.5])), .usage(page: 7, usage: 0), .usage(page: 7, usage: 6)]
        let exported = try MappingDocument(MappingDocument.encode(rule))
        let restored = try #require(exported.current?.snapshot.rules.first)
        try [rule.bindings, restored.bindings].forEach { bindings in
            #expect(bindings.map(\.trigger) == [.movement, .anyWheel, .key(page: 7, usage: 4)])
            #expect(bindings.prefix(2).allSatisfy { $0.outputs.first?.action == .motion(transform) && !$0.condition.isAlways })
            let outputs = try #require(bindings.last?.outputs)
            #expect(outputs.filter { $0.phase == .otherKey }.map(\.group) == [0, 1])
            #expect(outputs.map(\.action) == actions)
        }
    }

    @Test func anEmptyFunctionTargetOverridesTheDefaultMediaKey() throws {
        let source = Data(#"{"profiles":[{"fn_function_keys":[{"from":{"key_code":"f1"},"to":[]}]}]}"#.utf8)
        let document = try MappingDocument(source)
        let rule = try #require(document.current?.snapshot.rules.first)
        #expect(rule.bindings.first?.stage == .functionKeys)
        #expect(rule.bindings.first?.disposition == .pass)
        let exported = try MappingDocument(MappingDocument.encode(rule))
        #expect(exported.current?.snapshot.rules.first?.bindings.first?.disposition == .pass)
    }

    @Test func aRefusedConditionCannotBecomeAnUnconditionalBinding() throws {
        let source = Data(
            #"""
            {"title":"Scoped","rules":[{"manipulators":[{"type":"basic","from":{"key_code":"d"},
              "conditions":[{"type":"unknown_if"}],"to":{"key_code":"delete_forward"}}]}]}
            """#.utf8)
        let document = try MappingDocument(source)
        #expect(document.profiles.first?.snapshot.rules.isEmpty == true)
        #expect(document.refusals.first?.path == ["rules", "0", "manipulators", "0", "conditions", "0", "type"])
    }

    @Test func aCompiledProgramBindsOnlyTheCurrentEnvironment() throws {
        let expression = try RuleExpression("var n := max(2, count); if (role_string ilike 'ax*') { n^2; } else { n + missing; }")
        #expect(expression.evaluate(in: RuleContext(variables: ["role_string": .string("AXButton"), "count": 3])) == 9)
        #expect(expression.evaluate(in: RuleContext()) == 2)
        let clock = try RuleExpression("system.now.milliseconds + 5")
        #expect(clock.evaluate(in: RuleContext(milliseconds: 23)) == 28)
    }

    @Test func importingOneRuleUsesTheDestinationProfileAndItsOwnEnablement() throws {
        let base = try MappingDocument(Data(#"{"profiles":[{"name":"Initial","selected":true}]}"#.utf8))
        let selected = try base.editing(.duplicate(0, as: "External")).selecting("External")
        let asset = try MappingDocument(
            Data(
                #"""
                {"description":"Speaker","enabled":false,"manipulators":[
                  {"type":"basic","from":{"pointing_button":"button12"},"to":{"key_code":"mute"}}
                ]}
                """#.utf8))
        let installed = try selected.installing(asset)
        let rule = try #require(installed.current?.snapshot.rules.first)
        #expect(rule.enabled)
        #expect(installed.profiles.first?.snapshot.rules.isEmpty == true)
        #expect(rule.bindings.first?.outputs.first?.action == .usage(page: 12, usage: 226))
        var edited = rule
        edited.name = "Audio"
        let updated = try installed.replacing(edited)
        let reread = try MappingDocument(updated.source)
        #expect(reread.current?.snapshot.rules.first?.name == "Audio")
    }

    @Test func onlyThePreviewCapturesTheGeneratorsConsole() throws {
        let script = "console.log('one', 2); console.log('three'); ({rules: []})"
        let preview = try MappingDocument.evaluate(script)
        let document = try MappingDocument.evaluate(script, mode: .document)
        #expect(preview.console == "one 2\nthree")
        #expect(document.console.isEmpty)
        #expect(document.value == preview.value)
    }

    @Test func aVariableStreamDistinguishesFalseZeroAndText() throws {
        let command = try MappingCommand(["--set-variables", #"{"enabled":false,"count":0,"label":"0"}"#])
        #expect(command.operation == .assign(["enabled": .boolean(false), "count": 0, "label": .string("0")]))
    }
}
