internal import Encoding
internal import Foundation
private import HIDDevices
internal import InputMapping

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable nonisolated struct InputSettings: Equatable, Sendable {
    var unstick = true
    var contacts = ContactCounter.Options()
}

// --- [OPERATIONS] ----------------------------------------------------------------------

nonisolated extension RuleSnapshot where Action == ActionValue {
    static var standard: Self {
        let menu = ActionValue.radialMenu
        let triggers = [Trigger.gesture(.click, fingers: 3), .control(HIDPP.Control.ID.gestureButton.rawValue)]
        let bindings = triggers.map { TriggerBinding(trigger: $0, outputs: [TriggerBinding<ActionValue>.Output(action: menu)]) }
        return Self(rules: [MappingRule(name: String(localized: menu.descriptor.title), bindings: bindings)], timing: .init())
    }
}
