internal import AppKit
internal import CustomDump
internal import Foundation
internal import Testing
internal import WindowServer

@testable internal import Automation

// --- [TYPES] ---------------------------------------------------------------------------

private struct HostRole: CustomTestStringConvertible, Sendable {
    let host: String
    let name: String
    let role: NSAccessibility.Role
    let keys: Set<NSAccessibilitySearchKey>

    var testDescription: String { "\(host) \(name)" }
}

// --- [FIXTURES] ------------------------------------------------------------------------

private let hostRoles: [HostRole] = [
    HostRole(host: "WebKit", name: "Button", role: .button, keys: [.buttonSearchKey, .controlSearchKey]),
    HostRole(host: "WebKit", name: "PopUpButton", role: .popUpButton, keys: [.buttonSearchKey, .controlSearchKey]),
    HostRole(host: "WebKit", name: "Checkbox", role: .checkBox, keys: [.checkBoxSearchKey, .controlSearchKey]), HostRole(host: "WebKit", name: "Switch", role: .checkBox, keys: [.controlSearchKey]),
    HostRole(host: "WebKit", name: "ToggleButton", role: .checkBox, keys: [.buttonSearchKey, .controlSearchKey]),
    HostRole(host: "WebKit", name: "ColorWell", role: .colorWell, keys: [.controlSearchKey]), HostRole(host: "WebKit", name: "SpinButton", role: .incrementor, keys: [.controlSearchKey]),
    HostRole(host: "WebKit", name: "Slider", role: .slider, keys: [.controlSearchKey]), HostRole(host: "WebKit", name: "Heading", role: .headingRole, keys: [.headingSearchKey]),
    HostRole(host: "WebKit", name: "Link", role: .link, keys: [.linkSearchKey]), HostRole(host: "WebKit", name: "Tree", role: .outline, keys: [.outlineSearchKey]),
    HostRole(host: "WebKit", name: "RadioGroup", role: .radioGroup, keys: [.radioGroupSearchKey]), HostRole(host: "WebKit", name: "Tab", role: .radioButton, keys: []),
    HostRole(host: "WebKit", name: "TreeGrid", role: .table, keys: [.tableSearchKey]), HostRole(host: "WebKit", name: "TextArea", role: .textArea, keys: [.textFieldSearchKey, .controlSearchKey]),
    HostRole(host: "WebKit", name: "SearchField", role: .textField, keys: [.textFieldSearchKey, .controlSearchKey]), HostRole(host: "WebKit", name: "Canvas", role: .image, keys: []),
    HostRole(host: "WebKit", name: "Directory", role: .list, keys: []), HostRole(host: "WebKit", name: "ListBoxOption", role: .staticText, keys: []),
    HostRole(host: "Chromium", name: "kPdfActionableHighlight", role: .button, keys: [.controlSearchKey]),
    HostRole(host: "Chromium", name: "kComboBoxSelect", role: .popUpButton, keys: [.controlSearchKey]),
    HostRole(host: "Chromium", name: "kSwitch", role: .checkBox, keys: [.buttonSearchKey, .controlSearchKey]),
    HostRole(host: "Chromium", name: "kDocSubtitle", role: .headingRole, keys: [.headingSearchKey]), HostRole(host: "Chromium", name: "kDocBackLink", role: .link, keys: [.linkSearchKey]),
    HostRole(host: "Chromium", name: "kTree", role: .outline, keys: [.controlSearchKey]), HostRole(host: "Chromium", name: "kListGrid", role: .table, keys: [.tableSearchKey, .controlSearchKey]),
    HostRole(host: "Chromium", name: "kRadioGroup", role: .radioGroup, keys: [.radioGroupSearchKey]),
    HostRole(host: "Chromium", name: "kSearchBox", role: .textField, keys: [.textFieldSearchKey, .controlSearchKey]), HostRole(host: "Chromium", name: "kComboBoxGrouping", role: .comboBox, keys: []),
    HostRole(host: "Chromium", name: "kListBoxOption", role: .staticText, keys: [])
]

// --- [TESTS] ---------------------------------------------------------------------------

struct InterfaceQueryTests {
    @Test(arguments: hostRoles) private func searchesEveryKindOfElementAHostReportsUnderTheRole(reported: HostRole) {
        let keys = Set(InterfaceQuery.Criteria(role: reported.role).searchKeys)
        #expect(keys.contains(.anyTypeSearchKey) || !keys.isDisjoint(with: reported.keys))
    }

    @Test(arguments: [
        #"{"candidates":{"_tag":"siblings"}}"#, #"{"candidates":"children"}"#, #"{"candidates":{"_tag":"descendants","order":"native"}}"#,
        #"{"candidates":{"_tag":"search","keys":"AXButtonSearchKey"}}"#
    ]) func refusesCandidatesOfNoKnownForm(text: String) { #expect(throws: DecodingError.self) { try JSONDecoder().decode(InterfaceQuery.self, from: Data(text.utf8)) } }
}
