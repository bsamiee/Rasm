internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
internal import CoreGraphics
internal import Foundation
internal import KeyLayout
package import WindowServer

// --- [CONSTANTS] -----------------------------------------------------------------------

private let whitespaceCharacters: CharacterSet = .whitespacesAndNewlines

// --- [MODELS] --------------------------------------------------------------------------

@dynamicMemberLookup
struct Control: Encodable, Equatable, Sendable {
    // --- [TYPES]

    enum Kind: String, Codable, Sendable {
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

        var valued: Bool {
            switch self {
                case .toggle, .choice, .number, .measure, .text, .color, .date: true
                case .action, .collection, .row, .item, .region, .label: false
            }
        }

        var holdsValueAttribute: Bool {
            switch self {
                case .toggle, .number, .measure, .text, .color, .date, .item: true
                case .action, .choice, .collection, .row, .region, .label: false
            }
        }

        var defaultActions: Set<NSAccessibility.Action> {
            switch self {
                case .action, .toggle, .item: [.press]
                case .choice: [.press, .showMenu]
                case .number: [.increment, .decrement]
                case .collection, .row, .measure, .text, .color, .date, .region, .label: []
            }
        }

        private static let roles: [NSAccessibility.Role: Self] = [
            .menuBarItem: .item, .menuItem: .item, .checkBox: .toggle, .radioButton: .toggle, .disclosureTriangle: .toggle,
            .textField: .text, .textArea: .text, .popUpButton: .choice, .comboBox: .choice, .radioGroup: .choice,
            .tabGroup: .choice, .table: .collection, .outline: .collection, .list: .collection, .browser: .collection,
            .grid: .collection, .row: .row, .slider: .number, .incrementor: .number, .valueIndicator: .number,
            .levelIndicator: .number, .progressIndicator: .number, .busyIndicator: .number, .relevanceIndicator: .number,
            .splitter: .number, .colorWell: .color, .dateField: .date, .timeField: .date, .dateTimeAreaRole: .date,
            .menuButton: .action,
        ]

        private static let subroles: [NSAccessibility.Subrole: Self] = [
            .switch: .toggle,
            .toggle: .toggle,
            .searchField: .text,
            .secureTextField: .text,
        ]

        init?(_ element: AccessibilityElement, measured: Bool, recognized: RecognizedText? = nil) {
            let role: NSAccessibility.Role = element.role ?? .unknown
            let value: AttributeValue? = element.values[.value]
            let label = element.label(recognized: recognized)
            let bare: Bool = element.children.isEmpty && value == nil && label == nil && element.frame != nil && element.actions.allSatisfy { action in action == .showMenu }
            let subrole: Self? = element.subrole.flatMap { subrole in Self.subroles[subrole] }
            let kind: Self? =
                switch (Self.roles[role], subrole) {
                    case (.item, _) where role == .menuItem && label == nil: nil
                    case (.item, _): .item
                    case (_, _) where element.subrole == .secureTextField: .text
                    case (_, _) where measured && (role == .textField || role == .button): .measure
                    case (_, .some(let kind)), (.some(let kind), .none): kind
                    case (.none, .none) where value?.number != nil && (role == .group || role == .unknown): .number
                    case (.none, .none) where value?.date != nil: .date
                    case (.none, .none) where element.actions.contains(.increment): .number
                    case (.none, .none) where element.actions.contains(where: Self.action.defaultActions.contains): .action
                    case (.none, .none) where role == .staticText && element.worded && element.frame?.isEmpty == false: .label
                    case (.none, .none) where role == .unknown && bare: .region
                    case (.none, .none): nil
                }
            guard let kind else { return nil }
            self = kind
        }
    }

    enum Evidence: String, Codable, Sendable {
        case attribute
        case marked
    }

    struct Label: Encodable, Equatable, Sendable {
        enum Source: String, Encodable, Sendable {
            case value
            case roleDescription
            case recognized
        }

        let text: String
        let source: Source?
    }

    struct Option: Encodable, Equatable, Sendable {
        let label: String
        let ref: Int
        let help: String?
    }

    struct Range: Encodable, Equatable, Sendable {
        let minimum: Double?
        let maximum: Double?
        let step: Double?
        let wraps: Bool?

        init?(_ element: AccessibilityElement) {
            let minimum: Double? = element.values[.minValue]?.number
            let maximum: Double? = element.values[.maxValue]?.number
            let step: Double? = element.values[.valueIncrement]?.number
            let wraps: Bool? = element.flag(.valueWraps)
            guard minimum != nil || maximum != nil || step != nil || wraps != nil else { return nil }
            self.minimum = minimum
            self.maximum = maximum
            self.step = step
            self.wraps = wraps
        }
    }

    struct Shortcut: Encodable, Equatable, Sendable {
        let key: Key
        let modifiers: [Modifier]

        private static let named: [Key.Special] = Key.Special.allCases.filter { special in
            switch special {
                case .f20, .globe, .fn, .capsLock, .volumeUp, .volumeDown, .mute: false
                case .return, .enter, .tab, .space, .delete, .forwardDelete, .escape, .clear, .home, .end, .pageUp, .pageDown,
                    .left, .right, .down, .up, .help, .contextualMenu, .eisu, .kana, .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8,
                    .f9, .f10, .f11, .f12, .f13, .f14, .f15, .f16, .f17, .f18, .f19:
                    true
            }
        }

        init?(_ element: AccessibilityElement) {
            let character: Key? = element.text(.menuItemCmdChar).flatMap { text in
                text.count == 1 ? text.first.map { character in Key.Special(character: character).map(Key.special) ?? .character(character) } : nil
            }
            let virtual: Key? = element.values[.menuItemCmdVirtualKey]?.integer.map { code in
                let keyCode = CGKeyCode(clamping: code)
                let glyph = element.values[.menuItemCmdGlyph]?.integer.flatMap(Key.Special.init(glyph:))
                let special =
                    glyph.flatMap { special in Self.named.contains(special) ? special : nil }
                    ?? Self.named.first { candidate in candidate.codes.key == keyCode }
                return special.map(Key.special) ?? .code(keyCode)
            }
            guard let key = character ?? virtual else { return nil }
            let mask = AXMenuItemModifiers(rawValue: UInt32(clamping: element.values[.menuItemCmdModifiers]?.integer ?? 0))
            let masks: [(mask: AXMenuItemModifiers, modifier: Modifier)] = [(.shift, .shift), (.option, .option), (.control, .control), (.function, .function)]
            self.key = key
            let base: [Modifier] = mask.contains(.noCommand) ? [] : [.command]
            let extra: [Modifier] = masks.compactMap { pair in mask.contains(pair.mask) ? pair.modifier : nil }
            modifiers = base + extra
        }
    }

    enum Popup: String, Encodable, Sendable {
        case menu
        case listbox
        case tree
        case grid
        case dialog
    }

    enum Invalid: String, Encodable, Sendable {
        case `true`
        case grammar
        case spelling
    }

    enum Current: String, Encodable, Sendable {
        case `true`
        case page
        case step
        case location
        case date
        case time
    }

    enum Sort: String, Encodable, Sendable {
        case ascending
        case descending

        init?(_ direction: NSAccessibility.SortDirectionValue?) {
            switch direction {
                case .some(.ascending): self = .ascending
                case .some(.descending): self = .descending
                case .some, .none: return nil
            }
        }
    }

    struct TextRange: Codable, Equatable, Sendable {
        let location: Int
        let length: Int
    }

    struct Run: Encodable, Equatable, Sendable {
        let range: TextRange
        let text: String
        let attributes: [String: AttributeValue]
        let frame: CGRect?

        func referring(to refs: [Int: Int], in held: [Int: AccessibilityElement]) -> Self {
            let attachment: AccessibilityElement? = attributes[NSAttributedString.Key.accessibilityAttachment.rawValue]?.element.flatMap { id in held[id] }
            let translated: [String: AttributeValue] = attributes.compactMapValues { attribute in
                attribute.referring(to: refs)
            }
            let attached: [String: AttributeValue] =
                attachment?.text(.title).map { title in
                    translated.merging([NSAttributedString.Key.accessibilityAttachment.rawValue: .text(value: title)]) { _, title in title }
                } ?? translated
            return Self(range: range, text: text, attributes: attached, frame: frame)
        }
    }

    struct Scroll: Encodable, Equatable, Sendable {
        let contentSize: CGSize?
        let horizontalScrollBar: Double?
        let verticalScrollBar: Double?

        init?(area: AccessibilityElement?, in held: [Int: AccessibilityElement]) {
            guard let area, area.role == .scrollArea else { return nil }
            let content = area.values[.contentSize]?.size
            let room = area.frame?.size
            let axes: [(NSAccessibility.Attribute, KeyPath<CGSize, CGFloat>)] = [(.horizontalScrollBar, \.width), (.verticalScrollBar, \.height)]
            let entries: [(NSAccessibility.Attribute, Double)] = axes.compactMap { attribute, axis in
                guard content.flatMap({ content in room.map { shown in content[keyPath: axis] > shown[keyPath: axis] } }) != false else { return nil }
                return area.values[attribute]?.element.flatMap { bar in held[bar]?.values[.value]?.number }.map { position in (attribute, position) }
            }
            let bars = Dictionary(uniqueKeysWithValues: entries)
            contentSize = content
            horizontalScrollBar = bars[.horizontalScrollBar]
            verticalScrollBar = bars[.verticalScrollBar]
        }
    }

    struct Presentation: Encodable, Equatable, Sendable {
        let label: Label?
        let labels: [String]?
        let section: String?
        let help: String?
        let frame: CGRect?
    }

    struct Interaction: Encodable, Equatable, Sendable {
        var value: AttributeValue?
        let enabled: Bool?
        let focused: Bool?
        let selected: Evidence?
        let options: [Option]?
        let range: Range?
        let opens: Int?
        let opensPopup: Bool?
        let popup: Popup?
        let expanded: Bool?
        let actions: [String]?
        let alternateUIVisible: Bool?
        let invalid: Invalid?
        let required: Bool?
        let current: Current?

        private enum CodingKeys: CodingKey {
            case value, enabled, focused, selected, range, opens, opensPopup, popup, expanded, actions, alternateUIVisible, invalid, required, current
        }
    }

    struct Menu: Encodable, Equatable, Sendable {
        let mark: String?
        let shortcut: Shortcut?
        let separated: Bool?
        let alternate: Int?
    }

    struct Collection: Encodable, Equatable, Sendable {
        let level: Int?
        let index: Int?
        let parent: Int?
        let disclosedBy: Int?
        let total: Int?
        let sort: Sort?
        let column: String?
        let scroll: Scroll?

        private enum CodingKeys: CodingKey {
            case level, index, disclosedBy, total, sort, column, scroll
        }
    }

    struct Text: Encodable, Equatable, Sendable {
        let placeholder: String?
        let selectedTextRanges: [TextRange]?
        var numberOfCharacters: Int?
        let insertionPointLineNumber: Int?
        let runs: [Run]?
    }

    // --- [IDENTITY]

    let ref: Int
    let locator: Locator
    let kind: Kind
    let role: NSAccessibility.Role
    let subrole: NSAccessibility.Subrole?
    var positional: Bool { locator.positional }
    var group: Bool? { role == .group ? true : nil }

    // --- [DETAILS]

    let presentation: Presentation
    var interaction: Interaction
    let menu: Menu
    let collection: Collection
    var text: Text

    subscript<Value>(dynamicMember keyPath: KeyPath<Presentation, Value>) -> Value {
        presentation[keyPath: keyPath]
    }

    subscript<Value>(dynamicMember keyPath: KeyPath<Interaction, Value>) -> Value {
        interaction[keyPath: keyPath]
    }

    subscript<Value>(dynamicMember keyPath: WritableKeyPath<Interaction, Value>) -> Value {
        get { interaction[keyPath: keyPath] }
        set { interaction[keyPath: keyPath] = newValue }
    }

    subscript<Value>(dynamicMember keyPath: KeyPath<Menu, Value>) -> Value {
        menu[keyPath: keyPath]
    }

    subscript<Value>(dynamicMember keyPath: KeyPath<Collection, Value>) -> Value {
        collection[keyPath: keyPath]
    }

    subscript<Value>(dynamicMember keyPath: KeyPath<Text, Value>) -> Value {
        text[keyPath: keyPath]
    }

    subscript<Value>(dynamicMember keyPath: WritableKeyPath<Text, Value>) -> Value {
        get { text[keyPath: keyPath] }
        set { text[keyPath: keyPath] = newValue }
    }

    // --- [CODING]

    private enum CodingKeys: CodingKey {
        case ref, locator, kind, group, positional
    }

    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(ref, forKey: .ref)
        try fields.encode(locator, forKey: .locator)
        try fields.encode(kind, forKey: .kind)
        try fields.encodeIfPresent(group, forKey: .group)
        try fields.encode(positional, forKey: .positional)
        try presentation.encode(to: encoder)
        try interaction.encode(to: encoder)
        try menu.encode(to: encoder)
        try collection.encode(to: encoder)
        try text.encode(to: encoder)
    }
}

struct Container: Encodable, Equatable, Sendable {
    // --- [TYPES]

    enum Kind: String, Codable, Sendable {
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

        private static let roles: [NSAccessibility.Role: Self] = [
            .menuBar: .menuBar, .menu: .menu, .sheet: .sheet, .popover: .popover, .drawer: .drawer,
            .toolbar: .toolbar, .webAreaRole: .web, .layoutArea: .panel,
        ]

        private static let subroles: [NSAccessibility.Subrole: Self] = [
            .dialog: .dialog, .systemDialog: .dialog, .applicationDialog: .dialog,
            .applicationAlertDialog: .dialog, .floatingWindow: .panel, .systemFloatingWindow: .panel,
        ]

        init?(_ element: AccessibilityElement, root: Bool, in snapshot: AccessibilitySnapshot) {
            guard element.role != .application else { return nil }
            let stated: Self? = element.role.flatMap { role in Self.roles[role] } ?? element.subrole.flatMap { subrole in Self.subroles[subrole] }
            let kind: Self? =
                switch (stated, root, element.flag(.modal) == true) {
                    case (.menuBar, true, _): snapshot.extras == element.id ? .statusItem : .menuBar
                    case (.menu, true, _), (.sheet, _, _), (.popover, _, _), (.drawer, _, _), (.toolbar, _, _), (.web, _, _): stated
                    case (_, true, true): snapshot.regular ? .dialog : .prompt
                    case (.dialog, _, false), (.dialog, false, true): .dialog
                    case (.panel, true, _): .panel
                    case (.panel, false, _) where element.role == .layoutArea && !element.children.isEmpty: .panel
                    case (_, true, _): .window
                    case (_, false, _): nil
                }
            guard let kind else { return nil }
            self = kind
        }
    }

    // --- [PROPERTIES]

    let ref: Int
    let locator: Locator
    let kind: Kind
    let title: String?
    let help: String?
    let document: URL?
    let edited: Bool?
    let fullScreen: Bool?
    let minimized: Bool?
    let loaded: Bool?
    let loadingProgress: Double?
    let window: CGWindowID?
    let frame: CGRect?
    let layer: CGWindowLevel?
    let closed: Bool
    let modal: Bool
    let prompting: Bool
    let focused: Bool?
    let parent: Int?
    let `default`: Int?
    let cancel: Int?
    let close: Int?
    let windowButtons: [Int]?
    let text: [String]
    let runs: [Control.Run]?
    let truncated: Bool
    let opaque: Bool
    var controls: [Control]

    private enum CodingKeys: CodingKey {
        case ref, locator, kind, title, help, document, edited, fullScreen, minimized, loaded, loadingProgress, window, frame, layer, closed, modal, prompting, focused, `default`, cancel, close,
            windowButtons, text, runs, truncated, opaque
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AccessibilityElement {
    var statesSelection: Bool {
        let subroles: [NSAccessibility.Subrole] = [.segment, .tabButtonSubrole]
        return role == .radioButton || subrole.map(subroles.contains) == true
    }

    var worded: Bool {
        text(.value)?.unicodeScalars.contains { scalar in !scalar.properties.isWhitespace && scalar.properties.generalCategory != .privateUse } == true
    }

    func flag(_ attribute: NSAccessibility.Attribute) -> Bool? {
        values[attribute]?.bool ?? values[attribute]?.integer.map { value in value != 0 }
    }

    private var orderedChildren: [Int] {
        let stated: [Int] = values[.children]?.elements ?? []
        let ordered: [Int]? = values[.childrenInNavigationOrderAttribute]?.elements
        return ordered.flatMap { list in list.count == stated.count && Set(list) == Set(stated) ? list : nil } ?? stated
    }

    var elementChildren: [Int] {
        switch role {
            case .tabGroup:
                let tabs: [Int] = values[.tabs]?.elements ?? []
                let rest: [Int] = orderedChildren.filter { child in !tabs.contains(child) }
                return tabs + rest
            default:
                return orderedChildren
        }
    }

    var columns: [Int] {
        (values[.header]?.elements ?? []) + (values[.visibleColumns]?.elements ?? [])
    }

    func children(paging page: AccessibilitySnapshot.Page?) -> [Int] {
        page.flatMap { page in page.collection == id ? page.rows + columns : nil } ?? elementChildren
    }

    var position: Int? {
        values[.ariaPosInSet]?.integer.map { place in place - 1 }
    }

    func members(in held: [Int: AccessibilityElement], paging page: AccessibilitySnapshot.Page?) -> [Int] {
        children(paging: page).flatMap { child -> [Int] in
            let set: [Int] = held[child].map { member in member.position == nil ? member.positioned(in: held) : [] } ?? []
            return set.isEmpty ? [child] : set
        }
    }

    func members(in held: [Int: AccessibilityElement], paging page: AccessibilitySnapshot.Page?, within window: Range<Int>) -> [Int] {
        let members = members(in: held, paging: page)
        return Array(members[min(window.lowerBound, members.count)..<min(window.upperBound, members.count)])
    }

    func indices(of members: [Int], in held: [Int: AccessibilityElement]) -> [(Int, Int)] {
        let listed = members.compactMap { id in held[id] }
        let keyed = listed.compactMap { member in index(of: member).map { place in (member.id, place) } }
        return listed.contains { member in member.position == nil } && keyed.count < listed.count ? [] : keyed
    }

    private func index(of member: AccessibilityElement) -> Int? {
        member.position ?? values[.children]?.elements.firstIndex(of: member.id)
    }

    private func positioned(in held: [Int: AccessibilityElement]) -> [Int] {
        Array(
            sequence(state: (pending: [id], seen: Set<Int>())) { state -> Int? in
                while let next = state.pending.popLast() {
                    guard state.seen.insert(next).inserted, let node = held[next] else { continue }
                    if node.position != nil { return next }
                    state.pending.append(contentsOf: node.elementChildren.reversed())
                }
                return nil
            }
        )
    }

    func tabs(in held: [Int: AccessibilityElement]) -> [AccessibilityElement] {
        let stated: [AccessibilityElement] = (values[.tabs]?.elements ?? []).compactMap { tab in held[tab] }
        let selecting: [AccessibilityElement] = elementChildren.compactMap { child in held[child] }.filter(\.statesSelection)
        return stated + selecting.filter { tab in !stated.contains(where: { held in held.id == tab.id }) }
    }

    func label(recognized: RecognizedText?) -> Control.Label? {
        let stated: Control.Label? = labelled(.title) ?? labelled(.description) ?? labelled(.attributedDescription)
        return stated ?? recognized.map { line in Control.Label(text: line.text, source: .recognized) }
    }

    func optionText(recognized: RecognizedText? = nil) -> String? {
        label(recognized: recognized)?.text ?? text(.value)
    }

    func rowLabel(over cells: [Self], in held: [Int: Self]) -> Control.Label? {
        if let direct = label(recognized: nil) { return direct }
        return cells.lazy.compactMap { cell in cell.label(recognized: nil) ?? cell.caption(in: held) ?? cell.labelled(.value) }.first
    }

    func labelled(_ attribute: NSAccessibility.Attribute) -> Control.Label? {
        let stated: [AttributeValue] = values[attribute].map { value in value.list ?? [value] } ?? []
        let source: Control.Label.Source? =
            switch attribute {
                case .value: .value
                case .roleDescription: .roleDescription
                default: nil
            }
        return stated.lazy
            .compactMap { value in value.text?.trimmingCharacters(in: whitespaceCharacters) }
            .first { text in !text.isEmpty }
            .map { text in Control.Label(text: text, source: source) }
    }

    func caption(in held: [Int: AccessibilityElement]) -> Control.Label? {
        let titled: AccessibilityElement? = values[.titleUIElement]?.element.flatMap { title in held[title] }
        return titled.flatMap { element in element.label(recognized: nil) ?? element.labelled(.value) }
    }

    func identify(by label: Control.Label?, withholding withheld: (String) -> URL?) -> (role: NSAccessibility.Role, keys: [Locator.Step.Key]) {
        let document: Locator.Step.Key? = text(.document).flatMap(URL.init(string:)).map(Locator.Step.Key.document(at:))
        let keys: [Locator.Step.Key?] = [
            text(.identifier).map(Locator.Step.Key.identifier(value:)),
            text(.domIdentifier).map(Locator.Step.Key.identifier(value:)),
            document,
            label.flatMap { label in Locator.Step.Key.label(folding: label.text, withholding: withheld) },
        ]
        return (role ?? .unknown, keys.compactMap(\.self))
    }
}
