internal import CoreGraphics
internal import CoreHID
internal import CustomDump
internal import Foundation
internal import Keyboard
internal import Pointer
internal import Testing

@testable internal import InputMapping

// --- [FIXTURES] ------------------------------------------------------------------------

extension Trigger {
    fileprivate static let leftShift = key(page: 7, usage: 0xE1)
    fileprivate static let function = key(page: 0xFF, usage: 3)
    fileprivate static let f1 = key(page: 7, usage: 0x3A)
}

private func row(
    _ trigger: Trigger, _ outputs: [TriggerBinding<KeyboardRemapper.Output>.Output], stage: MappingStage = .complexModifications, required: CGEventFlags = [], allowed: CGEventFlags? = [],
    overrides: BindingTiming.Overrides = .init()
) -> TriggerBinding<KeyboardRemapper.Output> { TriggerBinding(trigger: trigger, stage: stage, required: required, allowed: allowed, isExclusive: false, overrides: overrides, outputs: outputs) }

// --- [TESTS] ---------------------------------------------------------------------------

struct StageTests {
    @Test func everyOutputOfASubstitutionPassesThroughTheRulesAfterIt() {
        var remapping = Remapping([row(.capsLock, [key(5), key(6)], stage: .simpleModifications), row(.b, [key(11)])])
        expectNoDifference(remapping.send(.capsLock, .down, at: 0), [.down(11), .up(11), .down(6)])
        expectNoDifference(remapping.send(.capsLock, .up, at: 20), [.up(6)])
    }

    @Test func aRuleSeesTheModifiersItsOwnStageLetThrough() {
        var remapping = Remapping([row(.leftControl, [key(5)]), row(.h, [key(0x50)], required: .maskControl)])
        expectNoDifference(remapping.send(.leftControl, .down, at: 0), [.down(5)])
        expectNoDifference(remapping.send(.h, .down, at: 10), [.down(11)])
    }

    @Test func mandatoryModifiersLiftForTheOutputAndReturnAfterIt() {
        var remapping = Remapping([row(.h, [key(0x50)], required: .maskControl)])
        expectNoDifference(remapping.send(.leftControl, .down, at: 0), [.down(0xE0)])
        expectNoDifference(remapping.send(.h, .down, at: 10), [.up(0xE0), .down(0x50)])
        expectNoDifference(remapping.send(.h, .up, at: 20), [.up(0x50), .down(0xE0)])
    }

    @Test func aLazyModifierMatchesAtOnceAndIsPostedWithTheNextKey() {
        var remapping = Remapping([row(.capsLock, [key(0xE1, lazy: true)]), row(.b, [key(6)], required: .maskShift)])
        expectNoDifference(remapping.send(.capsLock, .down, at: 0), [])
        expectNoDifference(remapping.send(.b, .down, at: 10), [.down(0xE1), .up(0xE1), .down(6)])
    }

    @Test func modifiersOfAnOutputLiftBeforeTheNextKey() {
        var remapping = Remapping([row(.a, [key(11, flags: .maskCommand)])])
        expectNoDifference(remapping.send(.a, .down, at: 0), [.down(0xE3), .down(11)])
        expectNoDifference(remapping.send(.b, .down, at: 10), [.up(0xE3), .down(5)])
        expectNoDifference(remapping.send(.a, .up, at: 20), [.up(11)])
    }
}

struct RemapperPhaseTests {
    @Test func aHoldReplacesTheKeyItsPressSent() {
        var remapping = Remapping([row(.a, [key(5), key(6, .held)])])
        expectNoDifference(remapping.send(.a, .down, at: 0), [.down(5)])
        expectNoDifference(remapping.wait(200), [.up(5), .down(6)])
        expectNoDifference(remapping.send(.a, .up, at: 250), [.up(6)])
    }

    @Test func aHoldTimeDelaysTheOutputsAfterIt() {
        var remapping = Remapping([row(.a, [.init(action: .key(page: 7, usage: 5), hold: .milliseconds(100)), key(6)])])
        expectNoDifference(remapping.send(.a, .down, at: 0), [.down(5)])
        expectNoDifference(remapping.wait(100), [.up(5), .down(6)])
        expectNoDifference(remapping.send(.a, .up, at: 150), [.up(6)])
    }

    @Test func aTapAloneSurvivesAKeyThatSendsNothing() {
        var remapping = Remapping([row(.space, [key(14), key(11, .alone)]), row(.capsLock, [key(0)])])
        expectNoDifference(remapping.send(.space, .down, at: 0), [.down(14)])
        expectNoDifference(remapping.send(.capsLock, .down, at: 10), [])
        expectNoDifference(remapping.send(.capsLock, .up, at: 20), [])
        expectNoDifference(remapping.send(.space, .up, at: 80), [.up(14), .down(11), .up(11)])
    }

    @Test func aClickEndsATapAlone() {
        var remapping = Remapping([row(.space, [key(11, .alone)])])
        expectNoDifference(remapping.send(.space, .down, at: 0), [])
        _ = remapping.route(.button(.left), .down, at: 10)
        expectNoDifference(remapping.send(.space, .up, at: 80), [])
    }

    @Test func theFirstAlternativeTheNextKeyMatchesReplacesTheOutput() {
        let alternatives = [key(13, .otherKey, otherKeys: [EventPattern(trigger: .h)]), key(6, .otherKey, otherKeys: [EventPattern(trigger: .anyKey)])]
        var remapping = Remapping([row(.space, [key(14)] + alternatives)])
        expectNoDifference(remapping.send(.space, .down, at: 0), [.down(14)])
        expectNoDifference(remapping.send(.h, .down, at: 10), [.up(14), .down(13), .down(11)])
        expectNoDifference(remapping.send(.b, .down, at: 20), [.down(5)])
        expectNoDifference(remapping.send(.space, .up, at: 30), [.up(13)])
    }

    @Test func aChordSendsItsMembersAndRunsItsLastReleaseListWhenTheLastOneLifts() {
        let chord = Trigger.chord([.j, .k])
        var replayed = Remapping([row(chord, [.init(phase: .pressed, action: .input)])])
        expectNoDifference(replayed.send(.j, .down, at: 0), [])
        expectNoDifference(replayed.send(.k, .down, at: 30), [.down(13), .up(13), .down(14)])
        var released = Remapping([row(chord, [key(5), key(6, .allReleased)])])
        _ = released.send(.j, .down, at: 0)
        expectNoDifference(released.send(.k, .down, at: 30), [.down(5)])
        expectNoDifference(released.send(.j, .up, at: 100), [.up(5)])
        expectNoDifference(released.send(.k, .up, at: 150), [.down(6), .up(6)])
    }

    @Test func motionIsReadAtTheEndOfAFixedWindow() {
        var overrides = BindingTiming.Overrides()
        (overrides[.sampling], overrides[.stepPause]) = (100, 100)
        var remapping = Remapping([row(.movement, [key(5, .right)], overrides: overrides)])
        expectNoDifference(remapping.send(.movement, .change, at: 0, delta: [15, 0]), [])
        expectNoDifference(remapping.send(.movement, .change, at: 50, delta: [10, 0]), [])
        expectNoDifference(remapping.wait(100), [.down(5), .up(5)])
        expectNoDifference(remapping.send(.movement, .change, at: 150, delta: [40, 0]), [])
        expectNoDifference(remapping.wait(300), [])
    }
}

struct FunctionKeysTests {
    private static func remapping(standard: Bool, _ rows: [TriggerBinding<String>] = [], launches: [HIDUsage: String] = [:]) -> Remapping {
        let snapshot = RuleSnapshot(rules: rows.isEmpty ? [] : [MappingRule(bindings: rows)], timing: .scripted)
        let rules = snapshot.keyboardRules(repeating: (.zero, .zero), functionKeys: FunctionKeys(areStandard: standard, launches: launches)) { action in
            launches.values.contains(action) ? .deferred : .key(page: 7, usage: 5)
        }
        return Remapping(rules.local)
    }

    @Test func aFunctionKeySendsItsLegendAndFnSendsThePlainKey() {
        var media = Self.remapping(standard: false)
        expectNoDifference(media.send(.f1, .down, at: 0), [.down(0x70, on: 0x0C)])
        expectNoDifference(media.send(.f1, .up, at: 10), [.up(0x70, on: 0x0C)])
        expectNoDifference(media.send(.function, .down, at: 20), [.down(3, on: 0xFF)])
        expectNoDifference(media.send(.f1, .down, at: 30), [.down(0x3A)])
    }

    @Test func theStandardSettingTurnsTheTwoAround() {
        var standard = Self.remapping(standard: true)
        expectNoDifference(standard.send(.f1, .down, at: 0), [.down(0x3A)])
        expectNoDifference(standard.send(.f1, .up, at: 10), [.up(0x3A)])
        expectNoDifference(standard.send(.function, .down, at: 20), [.down(3, on: 0xFF)])
        expectNoDifference(standard.send(.f1, .down, at: 30), [.down(0x70, on: 0x0C)])
    }

    @Test func aRowOfItsOwnReplacesALegend() {
        var custom = Self.remapping(standard: false, [TriggerBinding(trigger: .f1, stage: .functionKeys, outputs: [output(.pressed, "letter")])])
        expectNoDifference(custom.send(.f1, .down, at: 0), [.down(5)])
    }

    @Test func aLaunchKeyRunsItsActionAndTouchIDLocksTheScreen() {
        let calculator = HIDUsage.consumer(.alCalculator)
        var launching = Self.remapping(standard: false, launches: [calculator: "calculator"])
        expectNoDifference(launching.route(Trigger(calculator), .down, at: 0).performed.flatMap(\.emissions).map(\.output.action), [.deferred])
        expectNoDifference(launching.send(Trigger(.consumer(.menu)), .down, at: 10), [.pressed(HIDUsage(page: 0x0C, usage: 0x19E))])
    }
}

struct RemapperStatusTests {
    @Test func theLightFollowsCapsLockUntilARuleSetsIt() {
        let rows = [row(.a, [.init(action: .light(true))]), row(.b, [.init(action: .light(nil))])]
        var remapping = Remapping(rows)
        expectNoDifference(remapping.route(.a, .down, at: 0).lights, [true])
        expectNoDifference(remapping.route(.b, .down, at: 10).lights, [false])
    }

    @Test func aSleepShortcutWaitsBeforeItsKeyGoesDown() {
        var remapping = Remapping([row(.a, [key(0xB8, on: 0x0C, flags: [.maskCommand, .maskAlternate])])])
        let pauses = remapping.route(.a, .down, at: 0).compactMap { effect -> Duration? in
            switch effect {
            case .pause(let delay): delay
            case .keys, .pointer, .performed, .reply, .light: nil
            }
        }
        expectNoDifference(pauses, [.milliseconds(500)])
    }

    @Test func aStickyKeyIsReportedAndReleasedWithTheNextKey() {
        var remapping = Remapping([row(.capsLock, [.init(action: .sticky([.shift], change: .on))])])
        let latched = remapping.route(.capsLock, .down, at: 0)
        _ = remapping.route(.capsLock, .up, at: 10)
        expectNoDifference(latched.changes, [.down(0xE1)])
        expectNoDifference(remapping.send(.b, .down, at: 20), [.down(5)])
        expectNoDifference(remapping.send(.b, .up, at: 30), [.up(5), .up(0xE1)])
    }

    @Test func anOutputRunsOutsideABindingUntilItsPressEnds() {
        var remapping = Remapping([])
        let press = UUID()
        let output = TriggerBinding<KeyboardRemapper.Output>.Output(action: .key(page: 7, usage: 5), flags: .maskShift)
        func request(_ edge: PhysicalEvent.Edge) -> KeyboardRemapper.Request { .perform(.init(output: output, edge: edge, press: press), for: input(.a, edge, at: 0)) }
        expectNoDifference(remapping.receive(request(.down), at: 0).changes, [.down(0xE1), .down(5)])
        expectNoDifference(remapping.receive(request(.up), at: 10).changes, [.up(5), .up(0xE1)])
    }

    @Test func suspendingEveryDeviceSendsKeysUnchanged() {
        var remapping = Remapping([row(.a, [key(5)])], context: RuleContext(variables: [RuleContext.Fact.suspendsDevices.rawValue: .boolean(true)]))
        expectNoDifference(remapping.send(.a, .down, at: 0), [.down(4)])
    }
}
