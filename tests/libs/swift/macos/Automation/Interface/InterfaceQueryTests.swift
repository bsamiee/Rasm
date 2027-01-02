internal import AccessibilityControl
internal import AppKit
internal import CoreGraphics
internal import CustomDump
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

    @Test func decodesParameterizedReadsIndependentlyOfCandidateSelection() throws {
        func query(_ text: String) throws -> InterfaceQuery { try JSONDecoder().decode(InterfaceQuery.self, from: Data(text.utf8)) }
        let position = #""parameterized":{"_tag":"rangeForPosition","at":[-123.5,324]}"#
        let root = #""root":{"_tag":"point","at":[-150,245],"window":7}"#
        let style = try query(#"{"root":{"_tag":"focused"},"parameterized":{"_tag":"styleRangeForIndex","index":3}}"#)
        #expect(diff(style, .parameterized(root: .focused, attribute: .styleRangeForIndex(index: 3))) == nil)
        let size = try query(#"{"parameterized":{"_tag":"screenSizeForLayoutSize","size":[8.5,13]}}"#)
        #expect(diff(size, .parameterized(root: .application, attribute: .screenSizeForLayoutSize(size: CGSize(width: 8.5, height: 13)))) == nil)
        let name = "AXLineTextMarkerRangeForTextMarker"
        let line = try query(#"{"parameterized":{"_tag":"attribute","name":"\#(name)","parameter":{"_tag":"textMarker","bytes":"AQI="}}}"#)
        #expect(diff(line, .parameterized(root: .application, attribute: .attribute(name: name, parameter: .textMarker(bytes: Data([1, 2]))))) == nil)
        let range = try query("{\(root),\(position)}")
        #expect(diff(range, .parameterized(root: .point(at: CGPoint(x: -150, y: 245), window: 7), attribute: .rangeForPosition(at: CGPoint(x: -123.5, y: 324)))) == nil)
        #expect(throws: DecodingError.self) { try query(#"{\#(position),"candidates":{"_tag":"children"}}"#) }
        [#"{"_tag":"siblings"}"#, #""children""#, #"{"_tag":"descendants","order":"native"}"#, #"{"_tag":"search","keys":"AXButtonSearchKey"}"#].forEach { candidates in
            #expect(throws: DecodingError.self) { try query(#"{"candidates":\#(candidates)}"#) }
        }
    }

    @Test func aSelectionMatchesTheSubroleAndAttributesItStates() throws {
        let text = #"{"matching":{"role":"AXTextField","subrole":"AXSearchField","attributes":{"AXEnabled":true,"AXPlaceholderValue":"Search"}}}"#
        switch try JSONDecoder().decode(InterfaceQuery.self, from: Data(text.utf8)) {
        case .select(let selection):
            expectNoDifference(selection.criteria.subrole, .searchField)
            expectNoDifference(selection.criteria.attributes, [.enabled: .bool(true), .placeholderValue: .text("Search")])
        case .inspect, .parameterized: Issue.record("Expected a selection of elements")
        }
    }
}
