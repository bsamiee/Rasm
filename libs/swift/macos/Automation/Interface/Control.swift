public import AccessibilityControl
internal import Algorithms
public import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
public import CoreGraphics
public import Foundation
public import Keyboard
internal import MacOSSPI
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

@dynamicMemberLookup public struct Control: Encodable, Equatable, Sendable {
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
    public internal(set) var subrole: NSAccessibility.Subrole?
    public internal(set) var presentation: Presentation
    public internal(set) var interaction: Interaction
    public let menu: Menu
    public let collection: Collection
    public internal(set) var text: Text
    let sources: Sources

    public var positional: Bool { locator.positional }
    var group: Bool? { role == .group ? true : nil }

    public subscript<Value>(dynamicMember keyPath: KeyPath<Presentation, Value>) -> Value { presentation[keyPath: keyPath] }
    public subscript<Value>(dynamicMember keyPath: KeyPath<Interaction, Value>) -> Value { interaction[keyPath: keyPath] }
    public subscript<Value>(dynamicMember keyPath: KeyPath<Menu, Value>) -> Value { menu[keyPath: keyPath] }
    public subscript<Value>(dynamicMember keyPath: KeyPath<Collection, Value>) -> Value { collection[keyPath: keyPath] }
    public subscript<Value>(dynamicMember keyPath: KeyPath<Text, Value>) -> Value { text[keyPath: keyPath] }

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

extension Control {

    // --- [CLASSIFICATION]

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

        struct Traits: Sendable {
            enum LabelSource: Sendable { case content, row, title, description }
            enum SelectionSource: Sendable { case attribute, menuMark, tabGroup }

            var valued = false
            var holdsValueAttribute = false
            var isEditable = false
            var tracksCharacters = false
            var tracksRows = false
            var acceptsGeneratedLabel = false
            var label = LabelSource.description
            var selection = SelectionSource.tabGroup
            var defaultActions: Set<NSAccessibility.Action> = []
        }

        var traits: Traits {
            switch self {
            case .action: Traits(acceptsGeneratedLabel: true, label: .title, defaultActions: [.press])
            case .toggle: Traits(valued: true, holdsValueAttribute: true, acceptsGeneratedLabel: true, label: .title, defaultActions: [.press])
            case .choice: Traits(valued: true, acceptsGeneratedLabel: true, defaultActions: [.press, .showMenu])
            case .number: Traits(valued: true, holdsValueAttribute: true, defaultActions: [.increment, .decrement])
            case .measure, .date: Traits(valued: true, holdsValueAttribute: true, isEditable: true)
            case .text: Traits(valued: true, holdsValueAttribute: true, isEditable: true, tracksCharacters: true)
            case .color: Traits(valued: true, holdsValueAttribute: true)
            case .item: Traits(holdsValueAttribute: true, acceptsGeneratedLabel: true, label: .title, selection: .menuMark, defaultActions: [.press])
            case .collection: Traits(tracksRows: true)
            case .row: Traits(label: .row, selection: .attribute)
            case .region: Traits()
            case .label: Traits(label: .content)
            }
        }
    }

    public enum Evidence: String, Codable, Sendable {
        case attribute
        case marked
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

    public enum Orientation: String, Encodable, Sendable {
        case horizontal
        case vertical
    }

    // --- [DETAILS]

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

    public struct Scroll: Encodable, Equatable, Sendable {
        public let contentSize: CGSize?
        public let horizontalScrollBar: Double?
        public let verticalScrollBar: Double?
    }

    // --- [FACETS]

    public struct Presentation: Encodable, Equatable, Sendable {
        public internal(set) var label: Label?
        public let labels: [String]?
        public internal(set) var section: String?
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
        public internal(set) var valueDescription: String?
        public internal(set) var composing: AccessibilityControl.TextRange?
        public let enabled: Bool?
        public let focused: Bool?
        public let selected: Evidence?
        public internal(set) var options: [Option]?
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
        public let selectedTextRanges: [AccessibilityControl.TextRange]?
        public let numberOfCharacters: Int?
        public let insertionPointLineNumber: Int?
        public internal(set) var runs: [TextRun<Int>]?
    }

    struct Sources: Equatable, Sendable {
        var direct: Label? = nil
        var label: ElementID? = nil
        var section: ElementID? = nil
        var attachments: Set<ElementID> = []
    }
}

extension Control {
    func replacingContent(with value: AttributeValue<Int>? = nil, characters: Int? = nil) -> Self {
        var control = self
        control.interaction.value = value
        control.interaction.valueDescription = nil
        control.interaction.composing = nil
        control.text = Text(placeholder: text.placeholder, selectedTextRanges: nil, numberOfCharacters: characters, insertionPointLineNumber: nil, runs: nil)
        control.presentation.label = presentation.label.flatMap { held in held.source == .value ? nil : held }
        return control
    }

    func showing(_ content: Self) -> Self {
        var control = self
        control.subrole = content.subrole
        control.presentation.label = content.presentation.label
        control.text = content.text
        control.interaction.value = content.interaction.value
        control.interaction.valueDescription = content.interaction.valueDescription
        control.interaction.composing = content.interaction.composing
        return control
    }

    func withholding(_ withheld: Set<ElementID>, located: [Int: ElementID]) -> Self {
        let isWithheld = { (id: ElementID?) in id.map(withheld.contains) == true }
        let hidden = isWithheld(located[ref])
        var control = hidden ? replacingContent() : self
        control.presentation.label = hidden || isWithheld(sources.label) ? sources.direct : presentation.label
        control.presentation.section = isWithheld(sources.section) ? nil : presentation.section
        control.interaction.options = interaction.options?.filter { option in !isWithheld(located[option.ref]) }
        control.text.runs = sources.attachments.isDisjoint(with: withheld) ? control.text.runs : nil
        return control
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

extension Control.Sort { fileprivate static let directions: [NSAccessibility.SortDirectionValue: Control.Sort] = [.ascending: .ascending, .descending: .descending] }
extension Control.Orientation { fileprivate static let stated: [NSAccessibility.OrientationValue: Control.Orientation] = [.horizontal: .horizontal, .vertical: .vertical] }
extension Control.Label.Source { fileprivate static let named: [NSAccessibility.Attribute: Control.Label.Source] = [.value: .value, .roleDescription: .roleDescription] }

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

        var isPrompting: Bool { self == .sheet || self == .prompt }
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
    public internal(set) var text: [String]
    var textSources: [ElementID]
    public let runs: [TextRun<Int>]?
    public internal(set) var truncated: Bool
    public let opaque: Bool
    public internal(set) var controls: [Control]
}

extension Container {
    func replacingControls(_ moved: [Int: Control], removing removed: Set<Int>) -> Self {
        var container = self
        container.controls = controls.compactMap { held in removed.contains(held.ref) ? nil : moved[held.ref] ?? held }
        return container
    }

    func replacing(_ replacements: [Int: Control], withholding withheld: Set<ElementID>) -> Self {
        let lines = zip(textSources, text).filter { source, _ in !withheld.contains(source) }
        var container = self
        (container.textSources, container.text) = (lines.map(\.0), lines.map(\.1))
        container.controls = controls.compactMap { held in
            let shown = replacements[held.ref] ?? held
            let isReaddressed = held.locator.steps.last?.key.label != nil && (shown.label != held.label || shown.section != held.section)
            return isReaddressed && !withheld.isEmpty ? nil : shown
        }
        return container
    }
}

extension Container.Kind {
    fileprivate static let roles: [NSAccessibility.Role: Container.Kind] = [
        .window: .window, .menuBar: .menuBar, .menu: .menu, .sheet: .sheet, .popover: .popover, .drawer: .drawer, .toolbar: .toolbar, .webAreaRole: .web, .layoutArea: .panel
    ]

    fileprivate static let subroles: [NSAccessibility.Subrole: Container.Kind] = [
        .dialog: .dialog, .systemDialog: .dialog, .applicationDialog: .dialog, .applicationAlertDialog: .dialog, .floatingWindow: .panel, .systemFloatingWindow: .panel
    ]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension TextRun { var attachment: Reference? { attributes[.accessibilityAttachment]?.element } }

extension TextRun<ElementID> {
    func referring(to refs: [ElementID: Int], in held: [ElementID: ElementSnapshot<ElementID>]) -> TextRun<Int> {
        let named = resolving { refs[$0] }
        let title = attachment.flatMap { held[$0] }.flatMap { item in item.canDisclose ? item.text(.title) : nil }
        let titles = title.map { [NSAttributedString.Key.accessibilityAttachment: AttributeValue<Int>.text(value: $0)] } ?? [:]
        return TextRun<Int>(range: range, text: text, attributes: named.attributes.merging(titles) { _, title in title }, frame: frame)
    }
}

extension KeyChord { fileprivate static let menuModifiers: [(mask: AXMenuItemModifiers, modifier: Modifier)] = [(.shift, .shift), (.option, .option), (.control, .control), (.function, .function)] }

extension ElementSnapshot {

    // --- [CLASSIFICATION]

    func controlKind(measured: Bool, recognized: RecognizedText? = nil) -> Control.Kind? {
        let role = self.role ?? .unknown
        let value = contentValue
        return switch (Control.Kind.roles[role], subrole.flatMap { subrole in Control.Kind.subroles[subrole] }) {
        case (.item, _) where role == .menuItem && label(recognized: recognized) == nil: nil
        case (.item, _): .item
        case (_, .text): .text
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
        return tabs.nonEmpty.map { tabs in
            let members = Set(tabs)
            return tabs + ordered.filter { !members.contains($0) }
        } ?? ordered
    }

    var childRelationships: [NSAccessibility.Attribute] {
        switch role {
        case .table?, .outline?: values[.visibleRows]?.elements.isEmpty == false ? [.visibleRows, .header, .visibleColumns] : [.children, .visibleRows]
        case .list?: [.children, .visibleChildren]
        case .tabGroup?: [.children, .tabs]
        case .some, nil: [.children]
        }
    }

    var columns: [ID] { (values[.header]?.elements ?? []) + (values[.visibleColumns]?.elements ?? []) }
    var position: Int? { values[.ariaPosInSet]?.index.flatMap { place in place > 0 ? place - 1 : nil } }

    func tabs(in held: [ID: Self]) -> [Self] {
        ((values[.tabs]?.elements ?? []).compactMap { tab in held[tab] } + elementChildren.compactMap { child in held[child] }.filter(\.statesSelection)).uniqued(on: \.id)
    }

    // --- [ATTRIBUTES]

    var contentValue: AttributeValue<Reference>? {
        switch values[.value] {
        case .refused?, .malformed?, .unresolved?, .truncated?, .null?, nil: nil
        case .some where !canDisclose: nil
        case let value: value
        }
    }

    var worded: Bool { contentValue?.string?.unicodeScalars.contains { !$0.properties.isWhitespace && $0.properties.generalCategory != .privateUse } == true }
    var statesSelection: Bool { role == .radioButton || subrole == .segment || subrole == .tabButtonSubrole }
    var document: URL? { values[.document]?.documentURL }
    var sort: Control.Sort? { text(.sortDirection).flatMap { direction in Control.Sort.directions[NSAccessibility.SortDirectionValue(rawValue: direction)] } }
    var orientation: Control.Orientation? { text(.orientation).flatMap { stated in Control.Orientation.stated[NSAccessibility.OrientationValue(rawValue: stated)] } }

    var valueRange: Control.Range? {
        switch (values[.minValue]?.number, values[.maxValue]?.number, values[.valueIncrement]?.number, flag(.valueWraps)) {
        case (nil, nil, nil, nil): nil
        case (let minimum, let maximum, let step, let wraps): Control.Range(minimum: minimum, maximum: maximum, step: step, wraps: wraps)
        }
    }

    var composing: AccessibilityControl.TextRange? {
        let marked = values[.textInputMarkedRangeAttribute]?.characterRange
        return marked.flatMap { range in !range.isEmpty && range.upperBound <= (values[.numberOfCharacters]?.index ?? Int.max) ? AccessibilityControl.TextRange(range) : nil }
    }

    var shortcut: KeyChord? {
        let code = values[.menuItemCmdVirtualKey]?.integer.flatMap { CGKeyCode(exactly: $0) }
        let glyph = values[.menuItemCmdGlyph]?.integer.flatMap { Key.Special.glyphs[$0] }
        let key: Key? =
            switch (code, glyph) {
            case (let code?, _) where Key.keypad.contains(code): .code(code)
            case (_, let special?) where special != .capsLock: .special(special)
            case (_, _):
                text(.menuItemCmdChar).flatMap { text in text.count == 1 ? text.first : nil }.map(Key.init(_:))
                    ?? code.flatMap { code in code == Key.unmappedCode ? nil : Key.Special.byCode[code].map(Key.special) ?? .code(code) }
            }
        return key.map { key in
            let mask = AXMenuItemModifiers(rawValue: UInt32(clamping: values[.menuItemCmdModifiers]?.integer ?? 0))
            let modifiers: [Modifier] = (mask.contains(.noCommand) ? [] : [.command]) + KeyChord.menuModifiers.filter { entry in mask.contains(entry.mask) }.map(\.modifier)
            return KeyChord(key, Set(modifiers))
        }
    }

    func flag(_ attribute: NSAccessibility.Attribute) -> Bool? { values[attribute]?.flag }

    func visibleValue(scrollable: Bool) -> AttributeValue<Reference>? {
        let value = contentValue
        return switch (value?.string, role == .textArea ? values[.visibleCharacterRange]?.characterRange : nil) {
        case (let text?, let range?) where scrollable || range.lowerBound > 0: Range(NSRange(range), in: text).map { .text(value: String(text[$0])) }
        case (_, _): value
        }
    }

    func scroll(in held: [ID: Self]) -> Control.Scroll? {
        let (content, shown): (CGSize?, CGSize?) = (values[.contentSize]?.size, frame?.size)
        func offset(_ bar: NSAccessibility.Attribute, along axis: KeyPath<CGSize, CGFloat>) -> Double? {
            let fits = content.flatMap { content in shown.map { shown in content[keyPath: axis] <= shown[keyPath: axis] } } == true
            return fits ? nil : values[bar]?.element.flatMap { held[$0]?.contentValue?.number }
        }
        return role == .scrollArea
            ? Control.Scroll(contentSize: content, horizontalScrollBar: offset(.horizontalScrollBar, along: \.width), verticalScrollBar: offset(.verticalScrollBar, along: \.height)) : nil
    }

    // --- [IDENTIFICATION]

    var directLabel: Control.Label? { labelled(.title) ?? labelled(.description) }

    func label(recognized: RecognizedText?) -> Control.Label? {
        let descriptive: [NSAccessibility.Attribute] = [.attributedDescription, .embeddedImageDescriptionAttribute, .filename]
        let label = directLabel ?? (canDisclose ? descriptive.firstNonNil(labelled) : nil)
        return label ?? recognized.map { line in Control.Label(text: line.text, source: .recognized) }
    }

    func labelled(_ attribute: NSAccessibility.Attribute) -> Control.Label? {
        let field = attribute == .value ? contentValue : values[attribute]
        return (field.map { $0.list ?? [$0] } ?? []).lazy.compactMap { $0.string?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }.map { text in
            Control.Label(text: text, source: Control.Label.Source.named[attribute])
        }
    }

    func caption(in held: [ID: Self]) -> (label: Control.Label, source: ID)? {
        let title = canDisclose ? values[.titleUIElement]?.element.flatMap { title in held[title] } : nil
        return title.flatMap { title in title.canDisclose ? (title.label(recognized: nil) ?? title.labelled(.value)).map { (label: $0, source: title.id) } : nil }
    }

    func cellLabel(in held: [ID: Self] = [:]) -> (label: Control.Label, source: ID)? {
        label(recognized: nil).map { (label: $0, source: id) } ?? caption(in: held) ?? labelled(.value).map { (label: $0, source: id) }
    }

    func rowLabel(over cells: [Self], in held: [ID: Self]) -> (label: Control.Label, source: ID)? {
        let stated = label(recognized: nil).map { (label: $0, source: id) } ?? caption(in: held) ?? cells.firstNonNil { cell in cell.cellLabel(in: held) }
        let name = canDisclose ? values[.url]?.documentURL?.lastPathComponent : nil
        return stated ?? name?.nonEmpty.map { (label: Control.Label(text: $0, source: nil), source: id) }
    }

    func optionText(recognized: RecognizedText? = nil) -> String? { label(recognized: recognized)?.text ?? labelled(.value)?.text }

    func identify(by label: Control.Label?, reached attribute: NSAccessibility.Attribute? = nil, withholding names: Locator.PrivateNames) -> (role: NSAccessibility.Role, keys: [Locator.Step.Key]) {
        let keys: [Locator.Step.Key?] = [
            attribute.map { attribute in Locator.Step.Key.attribute(name: attribute.rawValue) }, (text(.identifier) ?? text(.domIdentifier)).map(Locator.Step.Key.identifier(value:)),
            document.map(Locator.Step.Key.document(at:)), label.flatMap { label in Locator.Step.Key.label(folding: label.text, withholding: names) }
        ]
        return (role ?? .unknown, keys.compactMap(\.self))
    }
}

extension ElementSnapshot<ElementID> {
    func rowIndex(in indices: [ID: Int]) -> Int? { values[.index]?.index ?? position ?? indices[id] }

    var totalRows: Int? {
        let attribute: NSAccessibility.Attribute = role == .list ? .children : .rows
        let field = observations.first { $0.name == attribute }
        let offset = field?.offset ?? 0
        let size = values[attribute]?.list?.count
        return switch rows ?? field?.count {
        case let count? where (0..<Int.max).contains(count) && (0...count).contains(offset) && (size ?? 0) <= count - offset: count
        case nil where offset == 0: size
        case .some, nil: nil
        }
    }

    func indices(of members: [ID], in held: [ID: Self], paging page: AccessibilitySnapshot.Page? = nil) -> [(ID, Int)] {
        let (offset, slots): (Int?, [ID?]) =
            switch page {
            case let page? where page.collection == id: (page.offset, page.rows.map(Optional.some))
            case .some, nil:
                [NSAccessibility.Attribute.rows, .children].firstNonNil { attribute in
                    values[attribute]?.list.map { slots in (observations.first { $0.name == attribute }?.offset, slots.map(\.element)) }
                } ?? (nil, [])
            }
        let indices: [ID: Int] =
            switch offset {
            case let offset? where (0...(Int.max - slots.count)).contains(offset):
                Dictionary(omittingRepeatedKeysIn: slots.enumerated().lazy.compactMap { index, slot in slot.map { ($0, offset + index) } })
            case .some, nil: [:]
            }
        return members.compactMap { held[$0] }.compactMap { member in (member.position ?? indices[member.id]).map { (member.id, $0) } }
    }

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
        switch (page, role, values[.visibleRows]?.elements, values[.visibleChildren]?.elements) {
        case (let page?, _, _, _) where page.collection == id: page.rows + columns
        case (_, let role?, let rows?, _) where (role == .table || role == .outline) && !rows.isEmpty: rows + columns
        case (_, .list, _, let visible?) where !visible.isEmpty && (children.isEmpty || visible.count < children.count): visible
        case (_, _, _, _): elementChildren
        }
    }

    func members(in held: [ID: Self], paging page: AccessibilitySnapshot.Page?, within window: Range<Int>? = nil) -> [ID] {
        let excluded = Set(columns)
        let members = children(paging: page).filter { !excluded.contains($0) }.flatMap { child -> [ID] in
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
