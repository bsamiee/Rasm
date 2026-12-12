package import AppKit
internal import CasePathsCore
package import CoreGraphics
package import Foundation
package import KeyLayout
package import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

@dynamicMemberLookup package struct Control: Encodable, Equatable, Sendable {
    // --- [TYPES]

    package enum Kind: String, Codable, Sendable {
        case action, toggle, choice, collection, row, number, measure, text, color, date, item, region, label

        var traits: (valued: Bool, holdsValueAttribute: Bool, defaultActions: Set<NSAccessibility.Action>) {
            switch self {
            case .action: (false, false, [.press])
            case .toggle: (true, true, [.press])
            case .choice: (true, false, [.press, .showMenu])
            case .number: (true, true, [.increment, .decrement])
            case .measure, .text, .color, .date: (true, true, [])
            case .item: (false, true, [.press])
            case .collection, .row, .region, .label: (false, false, [])
            }
        }
    }

    package enum Evidence: String, Codable, Sendable { case attribute, marked }

    package struct Label: Encodable, Equatable, Sendable {
        package enum Source: String, Encodable, Sendable { case value, roleDescription, recognized }

        package let text: String
        package let source: Source?
    }

    package struct Option: Encodable, Equatable, Sendable {
        package let label: String
        package let ref: Int
        package let help: String?
    }

    package struct Range: Encodable, Equatable, Sendable {
        package let minimum: Double?
        package let maximum: Double?
        package let step: Double?
        package let wraps: Bool?
    }

    package struct Shortcut: Encodable, Equatable, Sendable {
        package let key: Key
        package let modifiers: [Modifier]
    }

    package enum Popup: String, Encodable, Sendable { case menu, listbox, tree, grid, dialog }

    package enum Invalid: String, Encodable, Sendable { case `true`, grammar, spelling }

    package enum Current: String, Encodable, Sendable { case `true`, page, step, location, date, time }

    package enum Sort: String, Encodable, Sendable { case ascending, descending }

    package struct TextRange: Codable, Equatable, Sendable {
        package let location: Int
        package let length: Int
    }

    package struct Run: Encodable, Equatable, Sendable {
        package let range: TextRange
        package let text: String
        package let attributes: [String: AttributeValue]
        package let frame: CGRect?

        func referring(to refs: [AccessibilityElement.ID: Int], in held: [AccessibilityElement.ID: AccessibilityElement]) -> Self {
            let attachment = NSAttributedString.Key.accessibilityAttachment.rawValue
            let attached: [String: AttributeValue] = attributes[attachment]?.element.flatMap { id in held[id]?.text(.title) }.map { title in [attachment: .text(value: title)] } ?? [:]
            return Self(range: range, text: text, attributes: attributes.compactMapValues { attribute in attribute.referring(to: refs) }.merging(attached) { _, title in title }, frame: frame)
        }
    }

    package struct Scroll: Encodable, Equatable, Sendable {
        package let contentSize: CGSize?
        package let horizontalScrollBar: Double?
        package let verticalScrollBar: Double?
    }

    package struct Presentation: Encodable, Equatable, Sendable {
        package let label: Label?
        package let labels: [String]?
        package let section: String?
        package let help: String?
        package let frame: CGRect?
    }

    package struct Interaction: Encodable, Equatable, Sendable {
        package var value: AttributeValue?
        package let enabled: Bool?
        package let focused: Bool?
        package let selected: Evidence?
        package let options: [Option]?
        package let range: Range?
        package let opens: Int?
        package let opensPopup: Bool?
        package let popup: Popup?
        package let expanded: Bool?
        package let actions: [String]?
        package let alternateUIVisible: Bool?
        package let invalid: Invalid?
        package let required: Bool?
        package let current: Current?

        private enum CodingKeys: CodingKey { case value, enabled, focused, selected, range, opens, opensPopup, popup, expanded, actions, alternateUIVisible, invalid, required, current }
    }

    package struct Menu: Encodable, Equatable, Sendable {
        package let mark: String?
        package let shortcut: Shortcut?
        package let separated: Bool?
        package let alternate: Int?
    }

    package struct Collection: Encodable, Equatable, Sendable {
        package let level: Int?
        package let index: Int?
        package let parent: Int?
        package let disclosedBy: Int?
        package let total: Int?
        package let sort: Sort?
        package let column: String?
        package let scroll: Scroll?

        private enum CodingKeys: CodingKey { case level, index, disclosedBy, total, sort, column, scroll }
    }

    package struct Text: Encodable, Equatable, Sendable {
        package let placeholder: String?
        package let selectedTextRanges: [TextRange]?
        package var numberOfCharacters: Int?
        package let insertionPointLineNumber: Int?
        package let runs: [Run]?
    }

    // --- [IDENTITY]

    package let ref: Int
    package let locator: Locator
    package let kind: Kind
    package let role: NSAccessibility.Role
    package let subrole: NSAccessibility.Subrole?

    // --- [DETAILS]

    let presentation: Presentation
    var interaction: Interaction
    let menu: Menu
    let collection: Collection
    var text: Text

    package subscript<Value>(dynamicMember keyPath: KeyPath<Presentation, Value>) -> Value { presentation[keyPath: keyPath] }

    package subscript<Value>(dynamicMember keyPath: KeyPath<Interaction, Value>) -> Value { interaction[keyPath: keyPath] }

    package subscript<Value>(dynamicMember keyPath: WritableKeyPath<Interaction, Value>) -> Value {
        get { interaction[keyPath: keyPath] }
        set { interaction[keyPath: keyPath] = newValue }
    }

    package subscript<Value>(dynamicMember keyPath: KeyPath<Menu, Value>) -> Value { menu[keyPath: keyPath] }

    package subscript<Value>(dynamicMember keyPath: KeyPath<Collection, Value>) -> Value { collection[keyPath: keyPath] }

    package subscript<Value>(dynamicMember keyPath: KeyPath<Text, Value>) -> Value { text[keyPath: keyPath] }

    package subscript<Value>(dynamicMember keyPath: WritableKeyPath<Text, Value>) -> Value {
        get { text[keyPath: keyPath] }
        set { text[keyPath: keyPath] = newValue }
    }

    // --- [CODING]

    private enum CodingKeys: CodingKey { case ref, locator, kind, group, positional }

    package func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(ref, forKey: .ref)
        try fields.encode(locator, forKey: .locator)
        try fields.encode(kind, forKey: .kind)
        try fields.encodeIfPresent(role == .group ? true : nil, forKey: .group)
        try fields.encode(locator.positional, forKey: .positional)
        try ([presentation, interaction, menu, collection, text] as [any Encodable]).forEach { part in try part.encode(to: encoder) }
    }
}

package struct Container: Encodable, Equatable, Sendable {
    // --- [TYPES]

    package enum Kind: String, Codable, Sendable { case window, dialog, panel, sheet, popover, drawer, prompt, menuBar, statusItem, menu, toolbar, web }

    // --- [PROPERTIES]

    package let ref: Int
    package let locator: Locator
    package let kind: Kind
    package let title: String?
    package let help: String?
    package let document: URL?
    package let edited: Bool?
    package let fullScreen: Bool?
    package let minimized: Bool?
    package let loaded: Bool?
    package let loadingProgress: Double?
    package let window: CGWindowID?
    package let frame: CGRect?
    package let layer: CGWindowLevel?
    package let closed: Bool
    package let modal: Bool
    package let prompting: Bool
    package let focused: Bool?
    package let parent: Int?
    package let `default`: Int?
    package let cancel: Int?
    package let close: Int?
    package let windowButtons: [Int]?
    package let text: [String]
    package let runs: [Control.Run]?
    package let truncated: Bool
    package let opaque: Bool
    package var controls: [Control]

    private enum CodingKeys: CodingKey {
        case ref, locator, kind, title, help, document, edited, fullScreen, minimized, loaded, loadingProgress, window, frame, layer, closed, modal, prompting, focused, `default`, cancel, close,
            windowButtons, text, runs, truncated, opaque
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AccessibilityElement {
    // --- [CLASSIFICATION]

    private static let controlRoles: [NSAccessibility.Role: Control.Kind] = [
        .menuBarItem: .item, .menuItem: .item, .checkBox: .toggle, .radioButton: .toggle, .disclosureTriangle: .toggle, .textField: .text, .textArea: .text, .popUpButton: .choice, .comboBox: .choice,
        .radioGroup: .choice, .tabGroup: .choice, .table: .collection, .outline: .collection, .list: .collection, .browser: .collection, .grid: .collection, .row: .row, .slider: .number,
        .incrementor: .number, .valueIndicator: .number, .levelIndicator: .number, .progressIndicator: .number, .busyIndicator: .number, .relevanceIndicator: .number, .splitter: .number,
        .colorWell: .color, .dateField: .date, .timeField: .date, .dateTimeAreaRole: .date, .menuButton: .action
    ]

    private static let controlSubroles: [NSAccessibility.Subrole: Control.Kind] = [.switch: .toggle, .toggle: .toggle, .searchField: .text, .secureTextField: .text]

    private static let containerRoles: [NSAccessibility.Role: Container.Kind] = [
        .menuBar: .menuBar, .menu: .menu, .sheet: .sheet, .popover: .popover, .drawer: .drawer, .toolbar: .toolbar, .webAreaRole: .web, .layoutArea: .panel
    ]

    private static let containerSubroles: [NSAccessibility.Subrole: Container.Kind] = [
        .dialog: .dialog, .systemDialog: .dialog, .applicationDialog: .dialog, .applicationAlertDialog: .dialog, .floatingWindow: .panel, .systemFloatingWindow: .panel
    ]

    func controlKind(measured: Bool, recognized: RecognizedText?) -> Control.Kind? {
        let role = self.role ?? .unknown
        let value = values[.value]
        return switch (Self.controlRoles[role], subrole.flatMap { subrole in Self.controlSubroles[subrole] }) {
        case (.item, _) where role == .menuItem && label(recognized: recognized) == nil: nil
        case (.item, _): .item
        case _ where subrole == .secureTextField: .text
        case _ where measured && (role == .textField || role == .button): .measure
        case (_, .some(let kind)), (.some(let kind), .none): kind
        case (.none, .none) where value?.number != nil && (role == .group || role == .unknown): .number
        case (.none, .none) where value?.date != nil: .date
        case (.none, .none) where actions.contains(.increment): .number
        case (.none, .none) where actions.contains(where: Control.Kind.action.traits.defaultActions.contains): .action
        case (.none, .none) where role == .staticText && worded && frame?.isEmpty == false: .label
        case (.none, .none) where role == .unknown && children.isEmpty && value == nil && frame != nil && actions.allSatisfy({ action in action == .showMenu }) && label(recognized: recognized) == nil:
            .region
        case (.none, .none): nil
        }
    }

    func containerKind(root: Bool, in snapshot: AccessibilitySnapshot) -> Container.Kind? {
        let stated = role.flatMap { role in Self.containerRoles[role] } ?? subrole.flatMap { subrole in Self.containerSubroles[subrole] }
        return switch (stated, root, flag(.modal) == true) {
        case _ where role == .application: nil
        case (.menuBar, true, _): snapshot.extras == id ? .statusItem : .menuBar
        case (.menu, true, _), (.sheet, _, _), (.popover, _, _), (.drawer, _, _), (.toolbar, _, _), (.web, _, _): stated
        case (_, true, true): snapshot.regular ? .dialog : .prompt
        case (.dialog, _, false), (.dialog, false, true): .dialog
        case (.panel, true, _): .panel
        case (.panel, false, _) where role == .layoutArea && !children.isEmpty: .panel
        case (_, true, _): .window
        case (_, false, _): nil
        }
    }

    // --- [STRUCTURE]

    var elementChildren: [ID] {
        let stated = children
        let ordered = (values[.childrenInNavigationOrderAttribute]?.elements).flatMap { list in list.count == stated.count && Set(list) == Set(stated) ? list : nil } ?? stated
        return switch (role, values[.tabs]?.elements) {
        case (.some(.tabGroup), .some(let tabs)): tabs + ordered.filter { child in !tabs.contains(child) }
        case (_, _): ordered
        }
    }

    func children(paging page: AccessibilitySnapshot.Page?) -> [ID] {
        page.flatMap { page in page.collection == id ? page.rows + (values[.header]?.elements ?? []) + (values[.visibleColumns]?.elements ?? []) : nil } ?? elementChildren
    }

    var position: Int? { values[.ariaPosInSet]?.integer.map { place in place - 1 } }

    func members(in held: [ID: Self], paging page: AccessibilitySnapshot.Page?, within window: Range<Int>? = nil) -> [ID] {
        let members = children(paging: page).flatMap { child -> [ID] in
            let positioned: [ID] = sequence(state: (pending: [child], seen: Set<ID>())) { state -> ID?? in
                state.pending.popLast().map { next in
                    let node = state.seen.insert(next).inserted ? held[next] : nil
                    let below: [ID] = node.flatMap { node in node.position == nil ? node.elementChildren : nil } ?? []
                    state.pending.append(contentsOf: below.reversed())
                    return node?.position.map { _ in next }
                }
            }.compactMap(\.self)
            return positioned.isEmpty ? [child] : positioned
        }
        return window.map { window in Array(members[window.clamped(to: members.indices)]) } ?? members
    }

    // --- [FACTS]

    var worded: Bool { text(.value)?.unicodeScalars.contains { scalar in !scalar.properties.isWhitespace && scalar.properties.generalCategory != .privateUse } == true }

    func flag(_ attribute: NSAccessibility.Attribute) -> Bool? { values[attribute].flatMap { value in value.bool ?? value.integer.map { integer in integer != 0 } } }

    // --- [LABELS]

    func label(recognized: RecognizedText?) -> Control.Label? {
        labelled(.title) ?? labelled(.description) ?? labelled(.attributedDescription) ?? recognized.map { line in Control.Label(text: line.text, source: .recognized) }
    }

    func labelled(_ attribute: NSAccessibility.Attribute) -> Control.Label? {
        let source: Control.Label.Source? =
            switch attribute {
            case .value: .value
            case .roleDescription: .roleDescription
            default: nil
            }
        return (values[attribute].map { value in value.list ?? [value] } ?? []).lazy.compactMap { value in value.text?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { text in !text.isEmpty }
            .map { text in Control.Label(text: text, source: source) }
    }
}
