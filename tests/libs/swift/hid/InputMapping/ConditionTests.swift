internal import CoreGraphics
internal import CoreHID
internal import CustomDump
internal import Foundation
internal import HIDDevices
internal import Keyboard
internal import Testing

@testable internal import InputMapping

// --- [FIXTURES] ------------------------------------------------------------------------

private func identity(vendor: Int, product: Int = 1, usage: Int, transport: String = "USB", address: String = "") throws -> HIDConnection.Descriptor.Identity {
    let stored = #"{"vendorID":\#(vendor),"productID":\#(product),"transportName":"\#(transport)","physicalDeviceUniqueID":"\#(address)","reported":[{"page":1,"usage":\#(usage)}]}"#
    return try JSONDecoder().decode(HIDConnection.Descriptor.Identity.self, from: Data(stored.utf8))
}

// --- [TESTS] ---------------------------------------------------------------------------

struct PatternTests {
    @Test func anApplicationPatternReadsTheIdentifierOrTheExecutableOfAPlaceInTheHistory() throws {
        var context = RuleContext()
        context.activate(.init(identifier: "com.example.editor", executable: "/Applications/Editor.app/Contents/MacOS/Editor"))
        context.activate(.init(identifier: "com.example.browser"))
        let editor = try ApplicationPattern(executables: [TextPattern("/Editor$")], position: 1)
        #expect(RuleCondition.applicationMatching(editor).matches(context))
        #expect(try !RuleCondition.applicationMatching(ApplicationPattern(identifiers: [TextPattern("^com\\.example\\.editor$")])).matches(context))
        #expect(context.application == "com.example.browser")
        #expect(!RuleCondition.applicationMatching(ApplicationPattern()).matches(context))
    }

    @Test func aDevicePatternReadsNumbersTransportAndTraits() throws {
        let (keyboard, mouse) = (UUID(), UUID())
        let devices = try [
            keyboard: RuleContext.Device(interfaces: [identity(vendor: 1452, product: 7, usage: 6)], isBuiltInKeyboard: true), mouse: RuleContext.Device(interfaces: [identity(vendor: 9, usage: 2)])
        ]
        let context = RuleContext(device: keyboard, devices: devices)
        #expect(RuleCondition.deviceMatching(DevicePattern(vendorID: 1452, productID: 7, transport: "USB", traits: [.keyboard: true, .pointer: false])).matches(context))
        #expect(!RuleCondition.deviceMatching(DevicePattern(vendorID: 9)).matches(context))
        #expect(RuleCondition.deviceMatching(DevicePattern(traits: [.builtInKeyboard: true])).matches(context))
        #expect(RuleCondition.presentMatching(DevicePattern(traits: [.pointer: true])).matches(context))
    }

    @Test func aDevicePatternReadsTheAddressOfAWirelessInterface() throws {
        let keyboard = UUID()
        let device = try RuleContext.Device(interfaces: [identity(vendor: 9, usage: 6, transport: "Bluetooth", address: "aa-bb-cc-00-11-22")])
        let context = RuleContext(device: keyboard, devices: [keyboard: device])
        let stated = try JSONDecoder().decode(DevicePattern.self, from: Data(#"{"address":"qrvMABEi","traits":{}}"#.utf8))
        let other = try JSONDecoder().decode(DevicePattern.self, from: Data(#"{"address":"qrvMABEj","traits":{}}"#.utf8))
        #expect(RuleCondition.deviceMatching(stated).matches(context))
        #expect(!RuleCondition.deviceMatching(other).matches(context))
    }

    @Test func anInputSourcePatternReadsTheFirstLanguageTheIdentifierAndTheMode() throws {
        let stored = #"{"id":"com.apple.keylayout.US","languages":["en","fr"]}"#
        let source = try JSONDecoder().decode(KeyboardLayout.InputSource.self, from: Data(stored.utf8))
        let context = RuleContext(source: source)
        #expect(try RuleCondition.inputSourceMatching(InputSourcePattern(language: TextPattern("^en$"), id: TextPattern("US$"))).matches(context))
        #expect(try !RuleCondition.inputSourceMatching(InputSourcePattern(language: TextPattern("^fr$"))).matches(context))
        #expect(try !RuleCondition.inputSourceMatching(InputSourcePattern(modeID: TextPattern("."))).matches(context))
    }

    @Test func aKeyboardTreatedAsBuiltInCarriesTheTrait() throws {
        let id = UUID()
        let device = try KeyboardRemapper.Device(id: id, profile: nil, references: [], builtIn: false, options: .init(treatsAsBuiltIn: true), interfaces: [identity(vendor: 9, usage: 6)])
        let plan = KeyboardRemapper.Plan(rules: RuleSnapshot(rules: [], timing: .init()), keyboards: [device])
        #expect(plan.identities[id]?.traits == [.keyboard, .builtInKeyboard])
    }

    @Test func thePolicyLeavesPointersPadsAndSecurityKeysAlone() throws {
        let policy = KeyboardRemapper.Policy()
        #expect(try policy.includes([identity(vendor: 9, usage: 6)]))
        #expect(try !policy.includes([identity(vendor: 9, usage: 2)]))
        #expect(try !policy.includes([identity(vendor: 9, usage: 5)]))
        #expect(try !policy.includes([identity(vendor: 0x1050, usage: 6)]))
        #expect(try KeyboardRemapper.Policy(ignoresPointers: false).includes([identity(vendor: 9, usage: 2)]))
        #expect(try !KeyboardRemapper.Policy(ignoresPointers: false).includes([identity(vendor: 0x05AC, usage: 2)]))
    }

    @Test(arguments: [(1, true), (0x05AC, false)]) func vendorEventsAreSkippedOnDevicesAppleDidNotMake(vendor: Int, isIgnored: Bool) throws {
        let device = try KeyboardRemapper.Device(id: UUID(), profile: nil, references: [], builtIn: false, options: .init(ignoresVendorEvents: true), interfaces: [identity(vendor: vendor, usage: 6)])
        #expect(device.ignores(.generic(0xFF01, 1)) == isIgnored)
        #expect(!device.ignores(.keyboardOrKeypad(.keyboardA)))
    }
}

struct FactTests {
    @Test func aFactReadsLikeAVariableAndAnAbsentTextIsEmpty() throws {
        var context = RuleContext(window: "Inbox", element: .init(role: "AXTextField", windowFrame: CGRect(x: 10.9, y: -4.2, width: 300, height: 200)))
        context.preferences = .init(scrollsNaturally: false, usesStandardFunctionKeys: true)
        #expect(context[variable: "accessibility.focused_ui_element.role_string"] == .string("AXTextField"))
        #expect(context[variable: "accessibility.focused_ui_element.title_string"] == .string(""))
        #expect(context[variable: "accessibility.focused_ui_element.window_title_string"] == .string("Inbox"))
        #expect(context[variable: "accessibility.focused_ui_element.window_position_x"] == 10)
        #expect(context[variable: "accessibility.focused_ui_element.window_position_y"] == -4)
        #expect(RuleCondition.variable("system.use_fkeys_as_standard_function_keys", .boolean(true)).matches(context))
        #expect(RuleCondition.variable("system.scroll_direction_is_natural", .boolean(false)).matches(context))
    }

    @Test func aLiteralIsWrittenBeforeTheExpressionAfterItAndAnUnusableResultIsZero() throws {
        var context = RuleContext()
        context.apply(.init(name: "count", down: .sequence([.set(4), .expression(try RuleExpression("count + 1"))])), edge: .down)
        #expect(context.variables["count"] == 5)
        context.apply(.init(name: "count", down: .expression(try RuleExpression("0 / 0"))), edge: .down)
        #expect(context.variables["count"] == 0)
        context.apply(.init(name: "count", down: .unchanged, up: .set(3)), edge: .down)
        #expect(context.variables["count"] == 0)
    }

    @Test func fingersAndPalmsAreCountedByRegion() {
        var counter = ContactCounter(.init(touchDelay: .milliseconds(50)))
        let contacts: [ContactCounter.Contact] = [
            .init(id: 1, position: CGPoint(x: 0.1, y: 0.9), size: 1, isTouching: true), .init(id: 2, position: CGPoint(x: 0.6, y: 0.4), size: 1, isTouching: true),
            .init(id: 3, position: CGPoint(x: 0.8, y: 0.2), size: 3, isTouching: true)
        ]
        #expect(counter.receive(contacts, from: 7, at: .zero) == ContactCounts())
        let counts = counter.advance(to: .milliseconds(50))
        let context = RuleContext(contacts: counts)
        #expect(counts[.finger, .total] == 2)
        #expect(counts[.finger, .upperQuarter] == 1 && counts[.finger, .leftQuarter] == 1 && counts[.finger, .rightQuarter] == 0)
        #expect(counts[.finger, .lowerHalf] == 1 && counts[.finger, .rightHalf] == 1)
        #expect(counts[.palm, .total] == 1 && counts[.palm, .lowerHalf] == 1)
        #expect(RuleCondition.variable("multitouch_extension_finger_count_total", 2).matches(context))
        #expect(counter.receive([], from: 7, at: .milliseconds(60)) == ContactCounts())
    }
}

struct RuleEditTests {
    @Test func replacingADeviceCoversEveryConditionAndAction() {
        let (prior, next) = (UUID(), UUID())
        let condition = RuleCondition.all([.device(prior), .not(.any([.present(prior), .application("app.example")]))])
        let row = TriggerBinding(trigger: .a, condition: condition, outputs: [TriggerBinding<UUID>.Output(action: prior, condition: condition)])
        var snapshot = RuleSnapshot(rules: [MappingRule(condition: .device(prior), bindings: [row])], timing: .init())
        snapshot.replaceDevice(prior, with: next) { $0 == prior ? next : $0 }
        let replaced = RuleCondition.all([.device(next), .not(.any([.present(next), .application("app.example")]))])
        expectNoDifference(snapshot.rules.map(\.condition), [.device(next)])
        expectNoDifference(snapshot.bindings.map(\.condition), [replaced])
        expectNoDifference(snapshot.bindings.flatMap(\.outputs).map(\.condition), [replaced])
        expectNoDifference(snapshot.bindings.flatMap(\.outputs).map(\.action), [next])
    }

    @Test func aBindingStatesOnlyTheThresholdsItChanges() {
        var row = binding(.a, [output(.pressed, "a")])
        row[timing: .scripted].chord = .milliseconds(90)
        var shared = BindingTiming.scripted
        shared.longPress = .milliseconds(700)
        #expect(row[timing: shared].chord == .milliseconds(90))
        #expect(row[timing: shared].longPress == .milliseconds(700))
        #expect(row.overrides[.longPress] == nil)
    }

    @Test func alternativesOfOnePredicateStaySeparateAndTheFirstRuns() {
        let patterns = [EventPattern(trigger: .anyKey)]
        let first = TriggerBinding<String>.Output(phase: .otherKey, action: "first", otherKeys: patterns, group: 0)
        let second = TriggerBinding<String>.Output(phase: .otherKey, action: "second", otherKeys: patterns, group: 1)
        let run = Script([binding(.a, [output(.pressed, "held"), first, second])]).run([.send(input(.a, .down, at: 0)), .send(input(.b, .down, at: 10))])
        expectNoDifference(run.emissions.map(\.action), ["held", "held", "first"])
    }
}
