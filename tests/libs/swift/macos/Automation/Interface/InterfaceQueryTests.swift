internal import AppKit
internal import Foundation
internal import Testing

@testable internal import Automation

// --- [FIXTURES] ------------------------------------------------------------------------

private let hostRoles: [(String, NSAccessibility.Role, Set<NSAccessibilitySearchKey>)] = [
    ("WebKit Button", .button, [.buttonSearchKey, .controlSearchKey]), ("WebKit PopUpButton", .popUpButton, [.buttonSearchKey, .controlSearchKey]),
    ("WebKit Checkbox", .checkBox, [.checkBoxSearchKey, .controlSearchKey]), ("WebKit Switch", .checkBox, [.controlSearchKey]),
    ("WebKit ToggleButton", .checkBox, [.buttonSearchKey, .controlSearchKey]), ("WebKit ColorWell", .colorWell, [.controlSearchKey]), ("WebKit SpinButton", .incrementor, [.controlSearchKey]),
    ("WebKit Slider", .slider, [.controlSearchKey]), ("WebKit Heading", .headingRole, [.headingSearchKey]), ("WebKit Link", .link, [.linkSearchKey]), ("WebKit Tree", .outline, [.outlineSearchKey]),
    ("WebKit RadioGroup", .radioGroup, [.radioGroupSearchKey]), ("WebKit Tab", .radioButton, []), ("WebKit TreeGrid", .table, [.tableSearchKey]),
    ("WebKit TextArea", .textArea, [.textFieldSearchKey, .controlSearchKey]), ("WebKit SearchField", .textField, [.textFieldSearchKey, .controlSearchKey]), ("WebKit Canvas", .image, []),
    ("WebKit Directory", .list, []), ("WebKit ListBoxOption", .staticText, []), ("Chromium kPdfActionableHighlight", .button, [.controlSearchKey]),
    ("Chromium kComboBoxSelect", .popUpButton, [.controlSearchKey]), ("Chromium kSwitch", .checkBox, [.buttonSearchKey, .controlSearchKey]),
    ("Chromium kDocSubtitle", .headingRole, [.headingSearchKey]), ("Chromium kDocBackLink", .link, [.linkSearchKey]), ("Chromium kTree", .outline, [.controlSearchKey]),
    ("Chromium kListGrid", .table, [.tableSearchKey, .controlSearchKey]), ("Chromium kRadioGroup", .radioGroup, [.radioGroupSearchKey]),
    ("Chromium kSearchBox", .textField, [.textFieldSearchKey, .controlSearchKey]), ("Chromium kComboBoxGrouping", .comboBox, []), ("Chromium kListBoxOption", .staticText, [])
]

// --- [TESTS] ---------------------------------------------------------------------------

struct InterfaceQueryTests {
    @Test(arguments: hostRoles) func searchesEveryKindOfElementAHostReportsUnderTheRole(reported: String, role: NSAccessibility.Role, keys: Set<NSAccessibilitySearchKey>) {
        let requested = InterfaceQuery.Criteria(role: role).searchKeys
        #expect(requested.contains(.anyTypeSearchKey) || !keys.isDisjoint(with: requested), "\(reported)")
    }

    @Test(arguments: [
        #"{"candidates":{"_tag":"siblings"}}"#, #"{"candidates":"children"}"#, #"{"candidates":{"_tag":"descendants","order":"native"}}"#,
        #"{"candidates":{"_tag":"search","keys":"AXButtonSearchKey"}}"#
    ]) func refusesCandidatesOfNoKnownForm(text: String) { #expect(throws: DecodingError.self) { try JSONDecoder().decode(InterfaceQuery.self, from: Data(text.utf8)) } }
}
