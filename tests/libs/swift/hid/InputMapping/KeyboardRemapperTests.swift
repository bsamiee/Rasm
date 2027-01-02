internal import CoreGraphics
internal import CoreHID
internal import CustomDump
internal import Foundation
internal import Keyboard
internal import Pointer
internal import Testing

@testable internal import InputMapping

// --- [FIXTURES] ------------------------------------------------------------------------

struct Remapping {
    private(set) var state: KeyboardRemapper.State
    let device = UUID()

    init(_ rows: [TriggerBinding<KeyboardRemapper.Output>], session: KeyboardRemapper.Session = .attended, context: RuleContext = .init()) {
        self.init(RuleSnapshot(rules: [MappingRule(bindings: rows)], timing: .scripted), session: session, context: context)
    }

    init(_ rules: RuleSnapshot<KeyboardRemapper.Output>, session: KeyboardRemapper.Session = .attended, context: RuleContext = .init()) {
        let plan = KeyboardRemapper.Plan(rules: rules, session: session, options: .init(cancelWindow: .zero))
        state = KeyboardRemapper.State(plan, context: context, recording: nil)
    }

    mutating func route(_ trigger: Trigger, _ edge: PhysicalEvent.Edge, at milliseconds: Int, delta: SIMD2<Double> = .zero) -> [KeyboardRemapper.State.Effect] {
        state.route(input(trigger, edge, at: milliseconds, device: device, delta: delta), isForwarded: false)
    }

    mutating func send(_ trigger: Trigger, _ edge: PhysicalEvent.Edge, at milliseconds: Int, delta: SIMD2<Double> = .zero) -> [KeyboardReport.Change] {
        route(trigger, edge, at: milliseconds, delta: delta).changes
    }

    mutating func wait(_ milliseconds: Int) -> [KeyboardReport.Change] { state.advance(to: .milliseconds(milliseconds)).changes }

    mutating func receive(_ request: KeyboardRemapper.Request, at milliseconds: Int) -> [KeyboardRemapper.State.Effect] { state.receive(request, at: .milliseconds(milliseconds)) }
}

extension [KeyboardRemapper.State.Effect] {
    var changes: [KeyboardReport.Change] {
        flatMap { effect -> [KeyboardReport.Change] in
            switch effect {
            case .keys(let changes): changes
            case .pause, .pointer, .performed, .reply, .light: []
            }
        }
    }

    var reports: [VirtualPointer.Report] {
        compactMap { effect in
            switch effect {
            case .pointer(let report): report
            case .keys, .pause, .performed, .reply, .light: nil
            }
        }
    }

    var lights: [Bool] {
        compactMap { effect in
            switch effect {
            case .light(let state): state
            case .keys, .pause, .performed, .reply, .pointer: nil
            }
        }
    }

    var performed: [InputRouter<KeyboardRemapper.Output>.Decision] {
        compactMap { effect in
            switch effect {
            case .performed(let decision): decision
            case .keys, .pause, .pointer, .reply, .light: nil
            }
        }
    }
}

extension KeyboardReport.Change {
    static func down(_ usage: UInt16, on page: UInt16 = 7) -> Self { .pressed(HIDUsage(page: page, usage: usage)) }
    static func up(_ usage: UInt16, on page: UInt16 = 7) -> Self { .released(HIDUsage(page: page, usage: usage)) }
}

func key(
    _ usage: UInt16, on page: UInt16 = 7, _ phase: BindingPhase = .pressed, flags: CGEventFlags = [], lazy: Bool = false, otherKeys: [EventPattern] = []
) -> TriggerBinding<KeyboardRemapper.Output>.Output { .init(phase: phase, action: .key(page: page, usage: usage), flags: flags, lazy: lazy, otherKeys: otherKeys) }

// --- [TESTS] ---------------------------------------------------------------------------

struct KeyboardRemapperTests {
    private static let letter = KeyboardRemapper.Output.key(page: 7, usage: 5)

    private static func remapped(_ trigger: Trigger, to action: KeyboardRemapper.Output, condition: RuleCondition = .always) -> TriggerBinding<KeyboardRemapper.Output> {
        TriggerBinding(trigger: trigger, condition: condition, outputs: [TriggerBinding<KeyboardRemapper.Output>.Output(action: action)])
    }

    @Test(arguments: [
        (Trigger.a, true), (.anyKey, true), (.chord([.a, .b]), true), (.sequence([.a, .a]), true), (.chord([]), false), (.sequence([.a, .button(.left)]), false), (.button(.left), false),
        (.wheel(.vertical), false)
    ]) func onlyKeysAndCombinationsOfKeysAreKeyboardInput(trigger: Trigger, expected: Bool) { #expect(trigger.isKeyboardInput == expected) }

    @Test func onlyEnabledKeyboardBindingsReachTheRemapperWithTheirOutputsProjected() {
        let rules = [
            MappingRule(
                name: "keys",
                bindings: [
                    binding(.a, [output(.pressed, "letter")]), binding(.button(.right), [output(.pressed, "letter")]),
                    TriggerBinding(trigger: .b, disposition: .consume, outputs: [output(.pressed, "letter")]), TriggerBinding(trigger: .c, enabled: false, outputs: [output(.pressed, "letter")])
                ]), MappingRule(name: "off", enabled: false, bindings: [binding(.h, [output(.pressed, "letter")])])
        ]
        let projected = RuleSnapshot(rules: rules, timing: .scripted).keyboardRules(repeating: (.milliseconds(400), .milliseconds(40))) { _ in Self.letter }
        expectNoDifference(projected.local.rules.map { $0.bindings.map(\.trigger) }, [[.a, .b]])
        expectNoDifference(projected.local.rules.flatMap(\.bindings).map { $0.outputs.map(\.action) }, [[Self.letter], []])
        expectNoDifference(projected.local.timing.repeatDelay, .milliseconds(400))
        expectNoDifference(projected.local.timing.repeatInterval, .milliseconds(40))
        expectNoDifference(projected.forwarded, [])
    }

    @Test func keysSharedWithOtherDevicesAreForwardedWithEveryKeyTheyCombineWith() {
        let bindings = [
            binding(.chord([.a, .button(.right)]), [output(.pressed, "mixed")]), binding(.chord([.a, .b]), [output(.pressed, "keys")]), binding(.chord([.h, .j]), [output(.pressed, "keys")]),
            binding(.c, [output(.pressed, "key")])
        ]
        let projected = RuleSnapshot(rules: [MappingRule(bindings: bindings)], timing: .scripted).keyboardRules(repeating: (.zero, .zero)) { _ in .deferred }
        expectNoDifference(projected.forwarded, [.a, .b])
        expectNoDifference(projected.local.rules.flatMap(\.bindings).map(\.trigger), [.chord([.a, .b]), .chord([.h, .j]), .c])
    }

    @Test func aKeyThatDirectsMotionIsForwarded() {
        let projected = RuleSnapshot(rules: [MappingRule(bindings: [binding(.a, [output(.left, "scroll")])])], timing: .scripted).keyboardRules(repeating: (.zero, .zero)) { _ in .deferred }
        expectNoDifference(projected.forwarded, [.a])
    }

    @Test func secureInputKeepsBoundActionsAndStopsForwarding() {
        let rows = [Self.remapped(.a, to: Self.letter), Self.remapped(.b, to: .deferred)]
        var secured = Remapping(rows, session: .secured)
        expectNoDifference(secured.send(.a, .down, at: 0), [.down(5)])
        expectNoDifference(secured.route(.b, .down, at: 10).performed.flatMap(\.emissions).map(\.output.action), [.deferred])
    }

    @Test func thePlanForTheLoginWindowKeepsOnlyKeysThatNeedNoSession() throws {
        let bindings = [
            Self.remapped(.a, to: Self.letter), Self.remapped(.b, to: Self.letter, condition: .application("app.example")), Self.remapped(.c, to: .deferred), Self.remapped(.h, to: .light(true)),
            Self.remapped(.chord([.j, .button(.left)]), to: Self.letter)
        ]
        var options = KeyboardRemapper.Options()
        (options.runsUnattended, options.heldKeys) = (true, [.k])
        let device = KeyboardRemapper.Device(id: UUID(), profile: UUID(), references: [42], builtIn: true, options: .init(swapsISO: true))
        let plan = KeyboardRemapper.Plan(rules: RuleSnapshot(rules: [MappingRule(bindings: bindings)], timing: .scripted), forwarded: [.j], keyboards: [device], options: options)
        let unattended = try #require(plan.unattended)
        expectNoDifference(unattended.rules.rules.flatMap(\.bindings).map(\.trigger), [.a, .h])
        expectNoDifference(unattended.keyboards, [device])
        expectNoDifference(unattended.session, .unattended)
        expectNoDifference(unattended.forwarded, [])
        expectNoDifference(unattended.options.heldKeys, [])
        expectNoDifference(unattended.options.cancelWindow, .zero)
        options.runsUnattended = false
        expectNoDifference(KeyboardRemapper.Plan(rules: plan.rules, options: options).unattended, nil)
    }

    @Test func anOutputNamesTheUsagesItHolds() {
        expectNoDifference(KeyboardRemapper.Output.key(page: 7, usage: 0xE4).usages, [HIDUsage(page: 7, usage: 0xE4)])
        expectNoDifference(Set(KeyboardRemapper.Output.modifiers([.shift, .control]).usages), [Modifier.shift.usage, Modifier.control.usage])
        expectNoDifference(KeyboardRemapper.Output.sticky([.option]).usages, [Modifier.option.usage])
        expectNoDifference(KeyboardRemapper.Output.key(page: 7, usage: 4).trigger, .key(page: 7, usage: 4))
        expectNoDifference([KeyboardRemapper.Output.deferred, .light(true), .variable(.init(name: "layer", down: .set(1)))].flatMap(\.usages), [])
    }

    @Test func aPressReevaluatesItsReleaseExpressionAndUnsetRemovesTheEntry() throws {
        let assignment = try VariableAssignment(name: "layer", down: .set(.string("active")), up: .expression(RuleExpression("count * 2 + 1")))
        var context = RuleContext()
        context.apply(assignment, edge: .down)
        #expect(RuleCondition.variable("layer", .string("active")).matches(context))
        context.variables["count"] = 3
        context.apply(assignment, edge: .up)
        #expect(context.variables["layer"] == .integer(7))
        context.apply(.init(name: "layer", down: .unset), edge: .down)
        #expect(context.variables["layer"] == nil)
        #expect(RuleCondition.variable("layer", 0).matches(context))
        #expect(!RuleCondition.variable("layer", .boolean(false)).matches(context))
    }

    @Test func expressionsCompileOnDecodeAndInvalidArithmeticFailsInBothPolarities() throws {
        let predicate = try RuleCondition.expression(RuleExpression("(count + 2) * 3 >= 6 and absent == 0"))
        #expect(predicate.matches(RuleContext()))
        let invalid = try RuleCondition.expression(RuleExpression("0 / 0"))
        #expect(!invalid.matches(RuleContext()))
        #expect(!invalid.negated.matches(RuleContext()))
        #expect(throws: InputMappingError.self) { try RuleExpression("count + )") }
        #expect(throws: (any Error).self) { try JSONDecoder().decode(RuleExpression.self, from: Data(#""count + )""#.utf8)) }
    }

    @Test func cancellingOneKeyboardReleasesOnlyItsVariable() {
        let device = UUID()
        let assignment = VariableAssignment(name: "shift", down: .set(.boolean(true)), up: .set(.boolean(false)))
        let rule = MappingRule(bindings: [Self.remapped(.a, to: .variable(assignment))])
        let plan = KeyboardRemapper.Plan(rules: RuleSnapshot(rules: [rule], timing: .scripted))
        var state = KeyboardRemapper.State(plan, context: .init(), recording: nil)
        _ = state.route(input(.a, .down, at: 0, device: device), isForwarded: false)
        #expect(state.context.variables["shift"] == .boolean(true))
        _ = state.cancel(device: UUID(), at: .milliseconds(1))
        #expect(state.context.variables["shift"] == .boolean(true))
        _ = state.cancel(device: device, at: .milliseconds(2))
        #expect(state.context.variables["shift"] == .boolean(false))
    }

    @Test func mandatoryAnyCapturesBothSidesAndTheFirstValueWins() {
        let row = TriggerBinding(trigger: .a, integerValue: 2, mandatoryAny: true, outputs: [output(.pressed, "selected")])
        var event = input(.a, .down, at: 0, modifiers: [.maskShift, .maskCommand])
        event.integerValue = 2
        var pipeline = Pipeline(RuleSnapshot(rules: [MappingRule(bindings: [row])], timing: .scripted))
        var context = RuleContext()
        let first = pipeline.process(event, in: &context).decision
        event.integerValue = 3
        event.edge = .up
        let release = pipeline.process(event, in: &context).decision
        #expect(first.bindingID == row.id)
        #expect(release.start.integerValue == 2)
        #expect(release.emissions.first?.press == first.emissions.first?.press)
        event.edge = .down
        #expect(pipeline.process(event, in: &context).decision.bindingID == nil)
    }
}
