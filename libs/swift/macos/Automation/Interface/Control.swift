internal import Algorithms
public import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
public import CoreGraphics
public import Foundation
public import Keyboard
internal import OrderedCollections
public import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

@dynamicMemberLookup public struct Control: Encodable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case action
        case toggle
        case choice
        case collection
        case row
        case number
        case measure
        case text
        case color
        case date
        case item
        case region
        case label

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

    public enum Evidence: String, Codable, Sendable {
        case attribute
        case marked
    }

    public struct Label: Encodable, Equatable, Sendable {
        public enum Source: String, Encodable, Sendable {
            case value
            case roleDescription
            case recognized
        }

        public let text: String
        public let source: Source?
    }

    public struct Option: Encodable, Equatable, Sendable {
        public let label: String
        public let ref: Int
        public let help: String?
    }

    public struct Range: Encodable, Equatable, Sendable {
        public let minimum: Double?
        public let maximum: Double?
        public let step: Double?
        public let wraps: Bool?
    }

    public enum Popup: String, Encodable, Sendable {
        case menu
        case listbox
        case tree
        case grid
        case dialog
    }

    public enum Invalid: String, Encodable, Sendable {
        case `true`
        case grammar
        case spelling
    }

    public enum Current: String, Encodable, Sendable {
        case `true`
        case page
        case step
        case location
        case date
        case time
    }

    public enum Sort: String, Encodable, Sendable {
        case ascending
        case descending
    }

    public struct TextRange: Codable, Equatable, Sendable {
        public let location: Int
        public let length: Int
    }

    public enum Orientation: String, Encodable, Sendable {
        case horizontal
        case vertical
    }

    public struct Run<Reference: Hashable & Sendable>: Equatable, Sendable {
        public let range: TextRange
        public let text: String
        public let attributes: [String: AttributeValue<Reference>]
        public let frame: CGRect?

        func compactMap<Other: Hashable & Sendable>(_ transform: (Reference) -> Other?) -> Run<Other> {
            Run<Other>(range: range, text: text, attributes: attributes.compactMapValues { attribute in attribute.compactMap(transform) }, frame: frame)
        }
    }

    public struct Scroll: Encodable, Equatable, Sendable {
        public let contentSize: CGSize?
        public let horizontalScrollBar: Double?
        public let verticalScrollBar: Double?
    }

    public struct Presentation: Encodable, Equatable, Sendable {
        public let label: Label?
        public let labels: [String]?
        public let section: String?
        public let help: String?
        public let frame: CGRect?
    }

    public struct Interaction: Encodable, Equatable, Sendable {
        private enum CodingKeys: CodingKey {
            case value
            case valueDescription
            case composing
            case enabled
            case focused
            case selected
            case range
            case orientation
            case opens
            case opensPopup
            case popup
            case expanded
            case actions
            case alternateUIVisible
            case invalid
            case required
            case current
        }

        public internal(set) var value: AttributeValue<Int>?
        public let valueDescription: String?
        public let composing: TextRange?
        public let enabled: Bool?
        public let focused: Bool?
        public let selected: Evidence?
        public let options: [Option]?
        public let range: Range?
        public let orientation: Orientation?
        public let opens: Int?
        public let opensPopup: Bool?
        public let popup: Popup?
        public let expanded: Bool?
        public let actions: [String]?
        public let alternateUIVisible: Bool?
        public let invalid: Invalid?
        public let required: Bool?
        public let current: Current?
    }

    public struct Menu: Encodable, Equatable, Sendable {
        public let mark: String?
        public let shortcut: KeyChord?
        public let separated: Bool?
        public let alternate: Int?
    }

    public struct Collection: Encodable, Equatable, Sendable {
        private enum CodingKeys: CodingKey {
            case level
            case index
            case disclosedBy
            case total
            case sort
            case column
            case scroll
        }

        public let level: Int?
        public let index: Int?
        public let parent: Int?
        public let disclosedBy: Int?
        public let total: Int?
        public let sort: Sort?
        public let column: String?
        public let scroll: Scroll?
    }

    public struct Text: Encodable, Equatable, Sendable {
        public let placeholder: String?
        public let selectedTextRanges: [TextRange]?
        public internal(set) var numberOfCharacters: Int?
        public let insertionPointLineNumber: Int?
        public let runs: [Run<Int>]?
    }

    private enum CodingKeys: CodingKey {
        case ref
        case locator
        case kind
        case group
        case positional
    }

    public let ref: Int
    public let locator: Locator
    public let kind: Kind
    public let role: NSAccessibility.Role
    public let subrole: NSAccessibility.Subrole?
    public let presentation: Presentation
    public internal(set) var interaction: Interaction
    public let menu: Menu
    public let collection: Collection
    public internal(set) var text: Text

    public var positional: Bool { locator.positional }

    var group: Bool? { role == .group ? true : nil }

    public subscript<Value>(dynamicMember keyPath: KeyPath<Presentation, Value>) -> Value { presentation[keyPath: keyPath] }

    public subscript<Value>(dynamicMember keyPath: KeyPath<Interaction, Value>) -> Value { interaction[keyPath: keyPath] }

    subscript<Value>(dynamicMember keyPath: WritableKeyPath<Interaction, Value>) -> Value {
        get { interaction[keyPath: keyPath] }
        set { interaction[keyPath: keyPath] = newValue }
    }

    public subscript<Value>(dynamicMember keyPath: KeyPath<Menu, Value>) -> Value { menu[keyPath: keyPath] }

    public subscript<Value>(dynamicMember keyPath: KeyPath<Collection, Value>) -> Value { collection[keyPath: keyPath] }

    public subscript<Value>(dynamicMember keyPath: KeyPath<Text, Value>) -> Value { text[keyPath: keyPath] }

    subscript<Value>(dynamicMember keyPath: WritableKeyPath<Text, Value>) -> Value {
        get { text[keyPath: keyPath] }
        set { text[keyPath: keyPath] = newValue }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(ref, forKey: .ref)
        try fields.encode(locator, forKey: .locator)
        try fields.encode(kind, forKey: .kind)
        try fields.encodeIfPresent(group, forKey: .group)
        try fields.encodeIfPresent(positional ? true : nil, forKey: .positional)
        try ([presentation, interaction, menu, collection, text] as [any Encodable]).forEach { part in try part.encode(to: encoder) }
    }
}

public struct Container: Encodable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case window
        case dialog
        case panel
        case sheet
        case popover
        case drawer
        case prompt
        case menuBar
        case statusItem
        case menu
        case toolbar
        case web

        var isPrompting: Bool {
            switch self {
            case .sheet, .prompt: true
            case .window, .dialog, .panel, .popover, .drawer, .menuBar, .statusItem, .menu, .toolbar, .web: false
            }
        }
    }

    private enum CodingKeys: CodingKey {
        case ref
        case locator
        case kind
        case title
        case help
        case document
        case edited
        case fullScreen
        case minimized
        case loaded
        case loadingProgress
        case window
        case frame
        case layer
        case closed
        case modal
        case prompting
        case focused
        case `default`
        case cancel
        case close
        case windowButtons
        case text
        case runs
        case truncated
        case opaque
    }

    public let ref: Int
    public let locator: Locator
    public let kind: Kind
    public let title: String?
    public let help: String?
    public let document: URL?
    public let edited: Bool?
    public let fullScreen: Bool?
    public let minimized: Bool?
    public let loaded: Bool?
    public let loadingProgress: Double?
    public let window: CGWindowID?
    public let frame: CGRect?
    public let layer: CGWindowLevel?
    public let closed: Bool
    public let modal: Bool
    public let prompting: Bool
    public let focused: Bool?
    public let parent: Int?
    public let `default`: Int?
    public let cancel: Int?
    public let close: Int?
    public let windowButtons: [Int]?
    public let text: [String]
    public let runs: [Control.Run<Int>]?
    public let truncated: Bool
    public let opaque: Bool
    public internal(set) var controls: [Control]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Control.Run: Encodable where Reference: Encodable {}

extension Control.Run<ElementID> {
    func referring(to refs: [ElementID: Int], in held: [ElementID: AccessibilityElement<ElementID>]) -> Control.Run<Int> {
        let attachment = NSAttributedString.Key.accessibilityAttachment.rawValue
        let attached: [String: AttributeValue<Int>] = attributes[attachment]?.element.flatMap { id in held[id]?.text(.title) }.map { title in [attachment: .text(value: title)] } ?? [:]
        let named = compactMap { id in refs[id] }
        return Control.Run<Int>(range: range, text: text, attributes: named.attributes.merging(attached) { _, title in title }, frame: frame)
    }
}

extension Control.Kind {
    fileprivate static let roles: [NSAccessibility.Role: Control.Kind] = [
        .menuBarItem: .item, .menuItem: .item, .checkBox: .toggle, .radioButton: .toggle, .disclosureTriangle: .toggle, .textField: .text, .textArea: .text, .popUpButton: .choice, .comboBox: .choice,
        .radioGroup: .choice, .tabGroup: .choice, .table: .collection, .outline: .collection, .list: .collection, .browser: .collection, .grid: .collection, .row: .row, .slider: .number,
        .incrementor: .number, .valueIndicator: .number, .levelIndicator: .number, .progressIndicator: .number, .busyIndicator: .number, .relevanceIndicator: .number, .splitter: .number,
        .colorWell: .color, .dateField: .date, .timeField: .date, .dateTimeAreaRole: .date, .menuButton: .action, .link: .action
    ]

    fileprivate static let subroles: [NSAccessibility.Subrole: Control.Kind] = [.switch: .toggle, .toggle: .toggle, .searchField: .text, .secureTextField: .text]
}

extension Container.Kind {
    fileprivate static let roles: [NSAccessibility.Role: Container.Kind] = [
        .window: .window, .menuBar: .menuBar, .menu: .menu, .sheet: .sheet, .popover: .popover, .drawer: .drawer, .toolbar: .toolbar, .webAreaRole: .web, .layoutArea: .panel
    ]

    fileprivate static let subroles: [NSAccessibility.Subrole: Container.Kind] = [
        .dialog: .dialog, .systemDialog: .dialog, .applicationDialog: .dialog, .applicationAlertDialog: .dialog, .floatingWindow: .panel, .systemFloatingWindow: .panel
    ]
}

extension Control.Sort { fileprivate static let directions: [NSAccessibility.SortDirectionValue: Control.Sort] = [.ascending: .ascending, .descending: .descending] }

extension Control.Orientation { fileprivate static let stated: [NSAccessibility.OrientationValue: Control.Orientation] = [.horizontal: .horizontal, .vertical: .vertical] }

extension Control.Label.Source { fileprivate static let named: [NSAccessibility.Attribute: Control.Label.Source] = [.value: .value, .roleDescription: .roleDescription] }

extension KeyChord {
    fileprivate static let menuKeys: [Key.Special] = Key.Special.allCases.filter { special in special.codes.glyph != nil && special != .capsLock }

    fileprivate static let menuModifiers: [(mask: AXMenuItemModifiers, modifier: Modifier)] = [(.shift, .shift), (.option, .option), (.control, .control), (.function, .function)]
}

extension AccessibilityElement {

    // --- [CLASSIFICATION]

    func controlKind(measured: Bool, recognized: RecognizedText? = nil) -> Control.Kind? {
        let role = self.role ?? .unknown
        let value = values[.value]
        return switch (Control.Kind.roles[role], subrole.flatMap { subrole in Control.Kind.subroles[subrole] }) {
        case (.item, _) where role == .menuItem && label(recognized: recognized) == nil: nil
        case (.item, _): .item
        case _ where subrole == .secureTextField || subrole == .searchField: .text
        case _ where measured && (role == .textField || role == .button): .measure
        case (_, .some(let kind)), (.some(let kind), .none): kind
        case (.none, .none) where value?.number != nil && (role == .group || role == .unknown): .number
        case (.none, .none) where value?.date != nil: .date
        case (.none, .none) where actions.contains(.increment): .number
        case (.none, .none) where actions.contains(where: Control.Kind.action.traits.defaultActions.contains): .action
        case (.none, .none) where role == .staticText && worded && !(frame ?? .zero).isEmpty: .label
        case (.none, .none) where role == .unknown && children.isEmpty && value == nil && frame != nil && actions.allSatisfy({ action in action == .showMenu }) && label(recognized: recognized) == nil:
            .region
        case (.none, .none): nil
        }
    }

    // --- [HIERARCHY]

    var elementChildren: [ID] {
        let stated = children
        let ordered = (values[.childrenInNavigationOrderAttribute]?.elements).flatMap { list in list.count == stated.count && Set(list) == Set(stated) ? list : nil } ?? stated
        let tabs: [ID] = (role == .tabGroup ? values[.tabs]?.elements : nil) ?? []
        return tabs + ordered.filter { child in !tabs.contains(child) }
    }

    var columns: [ID] { (values[.header]?.elements ?? []) + (values[.visibleColumns]?.elements ?? []) }

    var position: Int? { values[.ariaPosInSet]?.index.flatMap { place in place > 0 ? place - 1 : nil } }

    func indices(of members: [ID], in held: [ID: Self]) -> [(ID, Int)] {
        let listed: [Self] = members.compactMap { member in held[member] }
        let placed: [(ID, Int)] = listed.compactMap { member in (member.position ?? children.firstIndex(of: member.id)).map { place in (member.id, place) } }
        return listed.contains { member in member.position == nil } && placed.count < listed.count ? [] : placed
    }

    func tabs(in held: [ID: Self]) -> [Self] {
        ((values[.tabs]?.elements ?? []).compactMap { tab in held[tab] } + elementChildren.compactMap { child in held[child] }.filter(\.statesSelection)).uniqued(on: \.id)
    }

    // --- [ATTRIBUTES]

    var worded: Bool { text(.value)?.unicodeScalars.contains { scalar in !scalar.properties.isWhitespace && scalar.properties.generalCategory != .privateUse } == true }

    var statesSelection: Bool { role == .radioButton || subrole == .segment || subrole == .tabButtonSubrole }

    func flag(_ attribute: NSAccessibility.Attribute) -> Bool? { values[attribute].flatMap { value in value.bool ?? value.integer.map { integer in integer != 0 } } }

    func visibleValue(scrollable: Bool) -> AttributeValue<Reference>? {
        let clipped: String? =
            role == .textArea
            ? values[.value]?.text.flatMap { value in
                values[.visibleCharacterRange]?.range.flatMap { range in
                    (scrollable || range.location > 0) ? Range(NSRange(location: range.location, length: range.length), in: value).map { shown in String(value[shown]) } : nil
                }
            } : nil
        return clipped.map(AttributeValue<Reference>.text(value:)) ?? values[.value]
    }

    var valueRange: Control.Range? {
        switch (values[.minValue]?.number, values[.maxValue]?.number, values[.valueIncrement]?.number, flag(.valueWraps)) {
        case (nil, nil, nil, nil): nil
        case (let minimum, let maximum, let step, let wraps): Control.Range(minimum: minimum, maximum: maximum, step: step, wraps: wraps)
        }
    }

    var sort: Control.Sort? { text(.sortDirection).flatMap { direction in Control.Sort.directions[NSAccessibility.SortDirectionValue(rawValue: direction)] } }

    var orientation: Control.Orientation? { text(.orientation).flatMap { stated in Control.Orientation.stated[NSAccessibility.OrientationValue(rawValue: stated)] } }

    var composing: Control.TextRange? { values[.textInputMarkedRangeAttribute]?.range.flatMap { range in range.length > 0 ? Control.TextRange(location: range.location, length: range.length) : nil } }

    var shortcut: KeyChord? {
        let mask = AXMenuItemModifiers(rawValue: UInt32(clamping: values[.menuItemCmdModifiers]?.integer ?? 0))
        let typed: Key? = text(.menuItemCmdChar).flatMap { text in text.count == 1 ? text.first : nil }.map(Key.init(_:))
        let key: Key? =
            typed
            ?? values[.menuItemCmdVirtualKey]?.integer.map { (code: Int) -> Key in
                let glyph: Key.Special? = values[.menuItemCmdGlyph]?.integer.flatMap { glyph in Key.Special.glyphs[glyph] }.flatMap { special in KeyChord.menuKeys.contains(special) ? special : nil }
                return (glyph ?? KeyChord.menuKeys.first { special in special.codes.key == CGKeyCode(clamping: code) }).map(Key.special) ?? .code(CGKeyCode(clamping: code))
            }
        let modifiers: [Modifier] = (mask.contains(.noCommand) ? [] : [.command]) + KeyChord.menuModifiers.filter { entry in mask.contains(entry.mask) }.map(\.modifier)
        return key.map { key in KeyChord(key, Set(modifiers)) }
    }

    func scroll(in held: [ID: Self]) -> Control.Scroll? {
        let (content, shown): (CGSize?, CGSize?) = (values[.contentSize]?.size, frame?.size)
        let axes: [(bar: NSAccessibility.Attribute, axis: KeyPath<CGSize, CGFloat>)] = [(.horizontalScrollBar, \.width), (.verticalScrollBar, \.height)]
        let offsets: [NSAccessibility.Attribute: Double] = Dictionary(
            uniqueKeysWithValues: axes.compactMap { (bar: NSAccessibility.Attribute, axis: KeyPath<CGSize, CGFloat>) -> (NSAccessibility.Attribute, Double)? in
                switch (content, shown) {
                case (let content?, let shown?) where content[keyPath: axis] <= shown[keyPath: axis]: nil
                case (.some, .some), (nil, _), (_, nil): values[bar]?.element.flatMap { scroller in held[scroller]?.values[.value]?.number }.map { offset in (bar, offset) }
                }
            })
        return role == .scrollArea ? Control.Scroll(contentSize: content, horizontalScrollBar: offsets[.horizontalScrollBar], verticalScrollBar: offsets[.verticalScrollBar]) : nil
    }

    // --- [IDENTIFICATION]

    func label(recognized: RecognizedText?) -> Control.Label? {
        let primary: Control.Label? = labelled(.title) ?? labelled(.description)
        let secondary: Control.Label? = labelled(.attributedDescription) ?? labelled(.embeddedImageDescriptionAttribute) ?? labelled(.filename)
        return primary ?? secondary ?? recognized.map { line in Control.Label(text: line.text, source: .recognized) }
    }

    func labelled(_ attribute: NSAccessibility.Attribute) -> Control.Label? {
        (values[attribute].map { value in value.list ?? [value] } ?? []).lazy.compactMap { value in value.text?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { text in !text.isEmpty }.map {
            text in Control.Label(text: text, source: Control.Label.Source.named[attribute])
        }
    }

    func caption(in held: [ID: Self]) -> Control.Label? {
        values[.titleUIElement]?.element.flatMap { title in held[title] }.flatMap { title in title.label(recognized: nil) ?? title.labelled(.value) }
    }

    func cellLabel(in held: [ID: Self] = [:]) -> Control.Label? { label(recognized: nil) ?? caption(in: held) ?? labelled(.value) }

    func rowLabel(over cells: [Self], in held: [ID: Self]) -> Control.Label? {
        let direct: Control.Label? = label(recognized: nil) ?? caption(in: held) ?? cells.firstNonNil { cell in cell.cellLabel(in: held) }
        let pathURL: URL? = values[.url]?.url ?? text(.url).flatMap(URL.init(string:))
        return direct ?? pathURL.map(\.lastPathComponent).flatMap { name in name.isEmpty ? nil : Control.Label(text: name, source: nil) }
    }

    func optionText(recognized: RecognizedText? = nil) -> String? { label(recognized: recognized)?.text ?? text(.value) }

    func identify(by label: Control.Label?, reached attribute: NSAccessibility.Attribute? = nil, withholding names: Locator.PrivateNames) -> (role: NSAccessibility.Role, keys: [Locator.Step.Key]) {
        let keys: [Locator.Step.Key?] = [
            attribute.map { attribute in Locator.Step.Key.attribute(name: attribute.rawValue) }, text(.identifier).map(Locator.Step.Key.identifier(value:)),
            text(.domIdentifier).map(Locator.Step.Key.identifier(value:)), text(.document).flatMap(URL.init(string:)).map(Locator.Step.Key.document(at:)),
            label.flatMap { label in Locator.Step.Key.label(folding: label.text, withholding: names) }
        ]
        return (role ?? .unknown, keys.compactMap(\.self))
    }
}

extension AccessibilityElement<ElementID> {
    func containerKind(root: Bool, in snapshot: AccessibilitySnapshot) -> Container.Kind? {
        let stated = subrole.flatMap { subrole in Container.Kind.subroles[subrole] } ?? role.flatMap { role in Container.Kind.roles[role] }
        let modal: Container.Kind? = flag(.modal) == true ? .prompt : nil
        let surface: Container.Kind? = root ? modal ?? stated ?? .window : nil
        return switch (role, stated, surface) {
        case (.some(.application), _, _): nil
        case (_, .menuBar, _?) where snapshot.bars[id] == .extrasMenuBar: .statusItem
        case (_, _, .prompt) where snapshot.regular: .dialog
        case (_, _, .prompt): .prompt
        case (_, .menuBar, _?), (_, .menu, _?), (_, .sheet, _), (_, .popover, _), (_, .drawer, _), (_, .toolbar, _), (_, .web, _), (_, .window, _), (_, .prompt, _), (_, .statusItem, _),
            (_, .dialog, _):
            stated
        case (_, .panel, nil) where role == .window || (role == .layoutArea && !children.isEmpty): .panel
        case (_, _, let surface?): surface
        case (_, .menuBar, nil), (_, .menu, nil), (_, .panel, nil), (_, nil, nil): nil
        }
    }

    func children(paging page: AccessibilitySnapshot.Page?) -> [ID] {
        let visible: [ID]? =
            switch role {
            case .table?, .outline?: (values[.visibleRows]?.elements).flatMap { rows in rows.isEmpty ? nil : rows + columns }
            case .list?: (values[.visibleChildren]?.elements).flatMap { items in !items.isEmpty && items.count < children.count ? items : nil }
            default: nil
            }
        return page.flatMap { page in page.collection == id ? page.rows + columns : nil } ?? visible ?? elementChildren
    }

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
}
