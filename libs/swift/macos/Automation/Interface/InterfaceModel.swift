package import AppKit
@unsafe @preconcurrency import ApplicationServices
import CasePathsCore
import CoreGraphics
import Foundation
import OrderedCollections
import RegexBuilder
import SPI

// --- [CONSTANTS] -----------------------------------------------------------------------

private let recognizedAttribute = NSAccessibility.Attribute(rawValue: "recognized")
private let keyEquivalentAttribute = NSAccessibility.Attribute(rawValue: "keyEquivalent")

// --- [MODELS] --------------------------------------------------------------------------

struct Hierarchy: Sendable {
    struct Page: Sendable {
        let multi: Int
        let rows: [Int]
    }

    var elements: [Element]
    var roots: [Int]
    let windows: [InstanceState.Window]
    let documents: [URL]
    let regular: Bool
    let focused: Int?
    var truncated: [Int]
    let extras: Int?
    var full: Set<Int> = []
    var recognized: [CGWindowID: [RecognizedLine]] = [:]
    var runs: [Int: [Control.Run]] = [:]
    var page: Page?

    var described: Set<CGWindowID> {
        let read: Set<Int> = Set(elements.map(\.id))
        let cut: Set<Int> = Set(truncated)
        return Set(
            elements.compactMap { (element: Element) -> CGWindowID? in
                cut.contains(element.id) || element.children.contains { (child: Int) -> Bool in read.contains(child) } ? element.window : nil
            }
        )
    }

    var unreadable: [CGWindowID: Int] {
        let described: Set<CGWindowID> = self.described
        let hollow: [(CGWindowID, Int)] = elements.compactMap { (element: Element) -> (CGWindowID, Int)? in
            element.window.flatMap { (window: CGWindowID) -> (CGWindowID, Int)? in described.contains(window) ? nil : (window, element.id) }
        }
        return Dictionary(hollow) { (first: Int, _: Int) -> Int in first }
    }

    var undescribed: [InstanceState.Window] {
        let (described, unreadable): (Set<CGWindowID>, [CGWindowID: Int]) = (self.described, self.unreadable)
        return windows.filter { row in
            row.onScreen && !described.contains(row.number) && (row.container == nil || unreadable[row.number] != nil)
                && (row.layer < InstanceState.Window.Band.mainMenu.level || row.band == .popUpMenu)
        }
    }

    var flyouts: [InstanceState.Window] { undescribed.filter { row in row.band == .modalPanel || row.band == .popUpMenu } }
}

struct Control: Encodable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case action
        case toggle
        case choice
        case multi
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
                case .toggle, .choice, .number, .measure, .color, .date: true
                case .action, .multi, .row, .text, .item, .region, .label: false
            }
        }

        var holdsValueAttribute: Bool {
            switch self {
                case .toggle, .number, .measure, .text, .color, .date, .label: true
                case .action, .choice, .multi, .row, .item, .region: false
            }
        }

        var defaultActions: Set<NSAccessibility.Action> {
            switch self {
                case .action, .multi, .row, .region: [.press, .pick, .confirm]
                case .text, .label: [.press, .pick]
                case .item: [.press, .pick, .confirm, .cancel]
                case .toggle, .choice, .number, .measure, .color, .date: [.press, .pick, .confirm, .increment, .decrement]
            }
        }

        private static let roles: [NSAccessibility.Role: Self] = [
            .menuBarItem: .item, .menuItem: .item, .checkBox: .toggle, .radioButton: .toggle, .disclosureTriangle: .toggle, .textField: .text, .textArea: .text, .popUpButton: .choice,
            .comboBox: .choice, .radioGroup: .choice, .tabGroup: .choice, .table: .multi, .outline: .multi, .list: .multi, .browser: .multi, .grid: .multi, .row: .row, .slider: .number,
            .incrementor: .number, .valueIndicator: .number, .levelIndicator: .number, .progressIndicator: .number, .busyIndicator: .number, .relevanceIndicator: .number,
            .splitter: .number, .colorWell: .color, NSAccessibility.Role(rawValue: kAXDateFieldRole): .date, NSAccessibility.Role(rawValue: kAXTimeFieldRole): .date,
            .dateTimeAreaRole: .date, .menuButton: .action,
        ]

        private static let subroles: [NSAccessibility.Subrole: Self] = [.switch: .toggle, .toggle: .toggle, .searchField: .text, .secureTextField: .text]

        init?(_ element: Element, measured: Bool) {
            let role: NSAccessibility.Role = element.role ?? .unknown
            let value: Fact? = element.facts[.value]
            let bare: Bool = element.children.isEmpty && value == nil && element.label == nil && element.frame != nil && element.actions.allSatisfy { action in action == .showMenu }
            let subrole: Self? = element.subrole.flatMap { (subrole: NSAccessibility.Subrole) -> Self? in Self.subroles[subrole] }
            let worded: Bool = element.text(.value)?.unicodeScalars.contains { scalar in !scalar.properties.isWhitespace && scalar.properties.generalCategory != .privateUse } == true
            let kind: Self? =
                switch (Self.roles[role], subrole) {
                    case (.item, _) where role == .menuItem && element.label == nil: nil
                    case (.item, _): .item
                    case (_, _) where measured && (role == .textField || role == .button): .measure
                    case (_, .some(let kind)), (.some(let kind), .none): kind
                    case (.none, .none) where value?.number != nil && (role == .group || role == .unknown): .number
                    case (.none, .none) where value?.date != nil: .date
                    case (.none, .none) where element.actions.contains(.increment): .number
                    case (.none, .none) where element.actions.contains(where: Self.action.defaultActions.contains): .action
                    case (.none, .none) where role == .staticText && worded && element.frame?.isEmpty == false: .label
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
    }

    struct Shortcut: Encodable, Equatable, Sendable {
        let key: Key
        let modifiers: [Modifier]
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
                case .some(NSAccessibility.SortDirectionValue.ascending): self = .ascending
                case .some(NSAccessibility.SortDirectionValue.descending): self = .descending
                case .some, .none: return nil
            }
        }
    }

    struct TextRange: Encodable, Equatable, Sendable {
        let location: Int
        let length: Int
    }

    struct Run: Encodable, Equatable, Sendable {
        let range: TextRange
        let text: String
        let attributes: [String: Fact]
        let frame: CGRect?
    }

    struct Scroll: Encodable, Equatable, Sendable {
        let contentSize: CGSize?
        let horizontalScrollBar: Double?
        let verticalScrollBar: Double?
    }

    let ref: Int
    let locator: Locator
    let kind: Kind
    let role: NSAccessibility.Role
    let subrole: NSAccessibility.Subrole?
    let group: Bool?
    let label: Label?
    let labels: [String]?
    let section: String?
    var value: Fact?
    let settable: Bool?
    let enabled: Bool?
    let focused: Bool?
    let selected: Evidence?
    let help: String?
    let frame: CGRect?
    let positional: Bool
    let options: [Option]?
    let range: Range?
    let mark: String?
    let shortcut: Shortcut?
    let keyEquivalent: String?
    let opens: Int?
    let separated: Bool?
    let alternate: Int?
    let placeholder: String?
    let level: Int?
    let index: Int?
    let parent: Int?
    let expanded: Bool?
    let actions: [String]?
    let alternateUIVisible: Bool?
    let disclosedBy: Int?
    let total: Int?
    let sort: Sort?
    let column: String?
    let scroll: Scroll?
    let selectedTextRanges: [TextRange]?
    var numberOfCharacters: Int?
    let insertionPointLineNumber: Int?
    let runs: [Run]?
    let invalid: Invalid?
    let required: Bool?
    let current: Current?

    private enum CodingKeys: CodingKey {
        case ref, locator, kind, group, label, labels, section, value, settable, enabled, focused, selected, help, frame, positional, range, mark, shortcut, keyEquivalent, opens, separated,
            alternate, placeholder, level, index, expanded, actions, alternateUIVisible, disclosedBy, total, sort, column, scroll, selectedTextRanges, numberOfCharacters,
            insertionPointLineNumber, runs, invalid, required, current
    }
}

struct Container: Encodable, Equatable, Sendable {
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

        func asking(modal: Bool) -> Bool {
            switch self {
                case .sheet, .prompt: true
                case .dialog: modal
                case .window, .panel, .popover, .drawer, .menuBar, .statusItem, .menu, .toolbar, .web: false
            }
        }

        private static let roles: [NSAccessibility.Role: Self] = [
            .menuBar: .menuBar, .menu: .menu, .sheet: .sheet, .popover: .popover, .drawer: .drawer, .toolbar: .toolbar, .webAreaRole: .web, .layoutArea: .panel,
        ]

        private static let subroles: [NSAccessibility.Subrole: Self] = [
            .dialog: .dialog, .systemDialog: .dialog, NSAccessibility.Subrole(rawValue: kAXApplicationDialogSubrole): .dialog,
            NSAccessibility.Subrole(rawValue: kAXApplicationAlertDialogSubrole): .dialog, .floatingWindow: .panel, .systemFloatingWindow: .panel,
        ]

        init?(_ element: Element, root: Bool, in hierarchy: Hierarchy) {
            guard element.role != .application else { return nil }
            let byRole: Self? = element.role.flatMap { (role: NSAccessibility.Role) -> Self? in Self.roles[role] }
            let bySubrole: Self? = element.subrole.flatMap { (subrole: NSAccessibility.Subrole) -> Self? in Self.subroles[subrole] }
            let stated: Self? = byRole ?? bySubrole
            let kind: Self? =
                switch (stated, root, element.flag(.modal) == true) {
                    case (.menuBar, true, _): hierarchy.extras == element.id ? .statusItem : .menuBar
                    case (.menu, true, _), (.sheet, _, _), (.popover, _, _), (.drawer, _, _), (.toolbar, _, _), (.web, _, _): stated
                    case (_, true, true): hierarchy.regular ? .dialog : .prompt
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

    let ref: Int
    let locator: Locator
    let kind: Kind
    let title: String?
    let help: String?
    let document: URL?
    let edited: Bool?
    let fullScreen: Bool?
    let loaded: Bool?
    let loadingProgress: Double?
    let window: CGWindowID?
    let frame: CGRect?
    let layer: Int?
    let closed: Bool
    let modal: Bool
    let asking: Bool
    let focused: Bool?
    let parent: Int?
    let `default`: Int?
    let cancel: Int?
    let close: Int?
    let windowButtons: [Int]?
    let text: [String]
    let truncated: Bool
    let unreadable: Bool
    var controls: [Control]

    private enum CodingKeys: CodingKey {
        case ref, locator, kind, title, help, document, edited, fullScreen, loaded, loadingProgress, window, frame, layer, closed, modal, asking, focused, `default`, cancel, close, windowButtons,
            text, truncated
        case unreadable
    }
}

package struct InterfaceModel: Encodable, Sendable {
    package enum Scope: Decodable, Sendable {
        case application
        case container(ref: Int)
        case menu(ref: Int)
        case rows(ref: Int, from: Int, count: Int)
        case text(ref: Int)
        case menus

        private enum CodingKeys: CodingKey {
            case application, container, menu, rows, text, menus
        }

        private enum Field: String, CodingKey {
            case tag = "_tag"
            case ref, from, count
        }

        package init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: Field.self)
            let tag: String = try fields.decode(String.self, forKey: .tag)
            self =
                switch CodingKeys(stringValue: tag) {
                    case .application: .application
                    case .container: try .container(ref: fields.decode(Int.self, forKey: .ref))
                    case .menu: try .menu(ref: fields.decode(Int.self, forKey: .ref))
                    case .rows: try .rows(ref: fields.decode(Int.self, forKey: .ref), from: fields.decode(Int.self, forKey: .from), count: fields.decode(Int.self, forKey: .count))
                    case .text: try .text(ref: fields.decode(Int.self, forKey: .ref))
                    case .menus: .menus
                    case nil: throw DecodingError.dataCorruptedError(forKey: .tag, in: fields, debugDescription: "\(tag) names no model scope")
                }
        }
    }

    package struct Known: Decodable, Sendable {
        let build: String?
        let containers: Set<String>
        let labels: Set<String>
    }

    indirect enum Node: Encodable, Sendable {
        private enum Key: String, CodingKey {
            case tag = "_tag"
            case children
        }

        case container(Container, children: [Self])
        case control(Control, children: [Self])
        case option(Control.Option)

        func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: Key.self)
            try fields.encodeIfPresent(Mirror(reflecting: self).children.first?.label, forKey: .tag)
            switch self {
                case .container(let held, let children):
                    try held.encode(to: encoder)
                    try fields.encode(children, forKey: .children)
                case .control(let held, let children):
                    try held.encode(to: encoder)
                    try fields.encode(children, forKey: .children)
                case .option(let held):
                    try held.encode(to: encoder)
                    try fields.encode([Self](), forKey: .children)
            }
        }
    }

    private enum CodingKeys: CodingKey {
        case sequence, elements, pointer
    }

    let sequence: Int
    let containers: [Container]
    let located: [Int: Int]
    var drawn: [Int: (window: CGWindowID, frame: CGRect)] = [:]
    var pointer: Pointer?

    var elements: [Node] {
        let refs: Set<Int> = Set(containers.map(\.ref))
        let (inside, roots): ([Container], [Container]) = containers.reduce(into: ([], [])) { split, each in
            each.parent.map { parent in parent != each.ref && refs.contains(parent) } == true ? split.0.append(each) : split.1.append(each)
        }
        let nested: [Int: [Container]] = Dictionary(grouping: inside) { container in container.parent ?? container.ref }
        func control(_ held: Control, cells: [Int: [Control]], rows: [Control] = []) -> Node {
            .control(held, children: (held.options ?? []).map(Node.option) + (cells[held.ref] ?? []).map { cell in control(cell, cells: cells) } + rows.map { row in control(row, cells: cells) })
        }
        func container(_ held: Container) -> Node {
            let listed: Set<Int> = Set(held.controls.map(\.ref))
            let (inner, top): ([Control], [Control]) = held.controls.reduce(into: ([], [])) { split, each in
                each.parent.map { parent in parent != each.ref && listed.contains(parent) } == true ? split.0.append(each) : split.1.append(each)
            }
            let cells: [Int: [Control]] = Dictionary(grouping: inner) { cell in cell.parent ?? cell.ref }
            let runs: [(held: Control, rows: [Control])] = top.reduce(into: []) { runs, each in
                if each.kind == .row, let last = runs.indices.last, runs[last].held.kind == .multi { runs[last].rows.append(each) } else { runs.append((held: each, rows: [])) }
            }
            return .container(held, children: runs.map { run in control(run.held, cells: cells, rows: run.rows) } + (nested[held.ref] ?? []).map(container))
        }
        return roots.map(container)
    }

    package func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(sequence, forKey: .sequence)
        try fields.encode(elements, forKey: .elements)
        try fields.encodeIfPresent(pointer, forKey: .pointer)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Element {
    fileprivate var label: Control.Label? {
        let attributes: [NSAccessibility.Attribute] = [.title, .description, recognizedAttribute, .userInputLabels, .filename]
        return attributes.lazy.compactMap { attribute in labelled(attribute) }.first
    }

    fileprivate var inputLabels: [String] { facts[.userInputLabels]?.list?.compactMap(\.text).filter { text in !text.isEmpty } ?? [] }

    fileprivate var optionText: String? { label?.text ?? text(.value) }

    fileprivate var statesSelection: Bool {
        let subroles: [NSAccessibility.Subrole] = [.segment, .tabButtonSubrole]
        return role == .radioButton || subrole.map(subroles.contains) == true
    }

    var children: [Int] {
        switch role {
            case .some(.table), .some(.outline): facts[.visibleRows].map { rows in rows.elements + columns } ?? facts[.children]?.elements ?? []
            case .some(.list): (facts[.visibleChildren] ?? facts[.children])?.elements ?? []
            case .some(.column): []
            case .some, .none: facts[.children]?.elements ?? []
        }
    }

    var columns: [Int] { (facts[.header]?.elements ?? []) + (facts[.visibleColumns]?.elements ?? []) }

    func children(paging page: Hierarchy.Page?) -> [Int] { page.flatMap { (page: Hierarchy.Page) -> [Int]? in page.multi == id ? page.rows + columns : nil } ?? children }

    func rowLabel(over cells: [Self], in held: [Int: Self]) -> Control.Label? {
        ([self] + cells).lazy.compactMap { (shown: Self) -> Control.Label? in shown.label ?? shown.caption(in: held) ?? shown.labelled(.value) }.first
    }

    fileprivate func labelled(_ attribute: NSAccessibility.Attribute) -> Control.Label? {
        let stated: [Fact] = facts[attribute].map { fact in fact.list ?? [fact] } ?? []
        let source: Control.Label.Source? =
            switch attribute {
                case .value: .value
                case .roleDescription: .roleDescription
                case recognizedAttribute: .recognized
                default: nil
            }
        return stated.lazy.compactMap(\.text).first { text in !text.isEmpty }.map { text in Control.Label(text: text, source: source) }
    }

    fileprivate func caption(in held: [Int: Element]) -> Control.Label? {
        let titled: Element? = facts[.titleUIElement]?.element.flatMap { title in held[title] }
        return (titled?.text(.value) ?? titled?.text(.title)).map { text in Control.Label(text: text, source: nil) }
    }

    func flag(_ attribute: NSAccessibility.Attribute) -> Bool? { facts[attribute]?.bool ?? facts[attribute]?.integer.map { value in value != 0 } }

    fileprivate func tabs(in held: [Int: Element]) -> [Element] {
        let stated: [Element] = (facts[.tabs]?.elements ?? []).compactMap { (tab: Int) -> Element? in held[tab] }
        let selecting: [Element] = children.compactMap { (child: Int) -> Element? in held[child] }.filter(\.statesSelection)
        return stated.isEmpty ? selecting : stated
    }

    fileprivate func identify(by label: Control.Label?, redacting withheld: [(name: String, url: URL)]) -> (role: NSAccessibility.Role, keys: [Locator.Step.Key]) {
        let document: Locator.Step.Key? = text(.document).flatMap(URL.init(string:)).map(Locator.Step.Key.document(at:))
        let keys: [Locator.Step.Key?] = [
            (text(.identifier) ?? text(NSAccessibility.Attribute(rawValue: kAXDOMIdentifierAttribute))).map(Locator.Step.Key.identifier),
            document,
            document == nil ? label.flatMap { label in .label(folding: label.text) } : nil,
        ]
        return (role: role ?? .unknown, keys: keys.compactMap { key in key?.redacting(withheld) } + [.sole])
    }
}

extension InterfaceModel {
    init(_ hierarchy: Hierarchy, sequence: Int, under: [Int: Locator] = [:], locale: Locale = .autoupdatingCurrent, ref intern: (Locator) -> Int) {
        let flyouts: Set<CGWindowID> = Set(hierarchy.flyouts.map(\.number))
        let unreadable: [CGWindowID: Int] = hierarchy.unreadable
        let read: [Int: Element] = Dictionary(hierarchy.elements.map { element in (element.id, element) }) { first, _ in first }
        let regions: [(head: Element, members: [Element], hosted: Bool)] = hierarchy.undescribed.map { (row: InstanceState.Window) -> (head: Element, members: [Element], hosted: Bool) in
            let id: Int = ~(Int(row.number) << 32)
            let recognized: [RecognizedLine] = (hierarchy.recognized[row.number] ?? []).sorted { first, second in (first.frame.minY, first.frame.minX) < (second.frame.minY, second.frame.minX) }
            let column: CGFloat? = recognized.map { (line: RecognizedLine) -> (shared: Int, edge: CGFloat) in
                (shared: recognized.count(where: { (other: RecognizedLine) -> Bool in abs(other.frame.minX - line.frame.minX) < line.frame.height }), edge: line.frame.minX)
            }.max { first, second in (first.shared, second.edge) < (second.shared, first.edge) }?.edge
            let lines: [(facts: [NSAccessibility.Attribute: Fact], frame: CGRect, section: String?)] = recognized.reduce(
                into: (section: String?.none, members: [(facts: [NSAccessibility.Attribute: Fact], frame: CGRect, section: String?)]())
            ) { walk, line in
                let heading: Bool = line.isTitle || column.map { edge in line.frame.minX < edge - line.frame.height } == true
                if heading { walk.section = line.text }
                let facts: [NSAccessibility.Attribute: Fact?] = [
                    .role: .text(value: (heading ? NSAccessibility.Role.staticText : .menuItem).rawValue),
                    (heading ? .value : recognizedAttribute): .text(value: line.text),
                    .enabled: heading ? nil : Fact.bool(value: line.enabled),
                    keyEquivalentAttribute: heading ? nil : line.keyEquivalentTranscript.map(Fact.text(value:)),
                ]
                walk.members.append((facts: facts.compactMapValues(\.self), frame: line.frame, section: heading ? nil : walk.section))
            }.members
            let menu: Bool = flyouts.contains(row.number)
            let members: [(facts: [NSAccessibility.Attribute: Fact], frame: CGRect, section: String?)] = menu ? lines : [(facts: [:], frame: row.frame, section: nil)]
            let sections: [Fact] = members.enumerated().compactMap { offset, member in
                member.section.map { section in Fact.record(fields: [sectionObjectKey: .element(id: id - 1 - offset), sectionDescriptionKey: .text(value: section)]) }
            }
            let listed: [Fact] = members.indices.map { (index: Int) -> Fact in .element(id: id - 1 - index) }
            let content: [NSAccessibility.Attribute: Fact] = [.children: .list(values: listed), .sections: .list(values: sections)]
            let window: [NSAccessibility.Attribute: Fact?] = [
                .role: .text(value: (menu ? NSAccessibility.Role.menu : .window).rawValue), .title: row.title.map(Fact.text(value:)), .position: .point(value: row.frame.origin),
                .size: .size(value: row.frame.size),
            ]
            let host: Element? = unreadable[row.number].flatMap { host in read[host] }
            let framed: [NSAccessibility.Attribute: Fact] = window.compactMapValues { (fact: Fact?) -> Fact? in fact }.merging(content) { (stated: Fact, _: Fact) -> Fact in stated }
            let synthetic = Element(id: id, facts: framed, actions: [], window: row.number)
            let head: Element =
                host.map { (host: Element) -> Element in
                    var hosted: Element = host
                    hosted.facts.merge(content) { (_: Fact, drawn: Fact) -> Fact in drawn }
                    return hosted
                } ?? synthetic
            let shown: [Element] = members.enumerated().map { offset, member -> Element in
                let placed: [NSAccessibility.Attribute: Fact] = [.position: .point(value: member.frame.origin), .size: .size(value: member.frame.size)]
                return Element(id: id - 1 - offset, facts: member.facts.merging(placed) { (stated: Fact, _: Fact) -> Fact in stated }, actions: [], window: row.number)
            }
            return (head: head, members: shown, hosted: host != nil)
        }
        let drawnElements: [Element] = regions.flatMap { (region: (head: Element, members: [Element], hosted: Bool)) -> [Element] in [region.head] + region.members }
        let drawnPairs: [(Int, Element)] = drawnElements.map { (element: Element) -> (Int, Element) in (element.id, element) }
        let held: [Int: Element] = read.merging(drawnPairs) { (_: Element, drawn: Element) -> Element in drawn }
        let regionHeads: Set<Int> = Set(regions.map(\.head.id))
        let home: URL = .homeDirectory
        let documents: OrderedSet<URL> = OrderedSet(hierarchy.documents + held.values.compactMap { (element: Element) -> URL? in element.text(.document).flatMap(URL.init(string:)) })
        let places: [(text: String, url: URL)] =
            documents.flatMap { (url: URL) -> [(text: String, url: URL)] in [(text: url.lastPathComponent, url: url), (text: url.deletingPathExtension().lastPathComponent, url: url)] }
            + [(text: home.lastPathComponent, url: home), (text: NSUserName(), url: home)]
        let withheld: [(name: String, url: URL)] = places.compactMap { (entry: (text: String, url: URL)) -> (name: String, url: URL)? in
            Locator.Step.Key.label(folding: entry.text)?[case: \.label].map { name in (name: name, url: entry.url) }
        }.sorted { first, second in first.name.count > second.name.count }
        let drawnRoots: [Int] = regions.compactMap { (region: (head: Element, members: [Element], hosted: Bool)) -> Int? in region.hosted ? nil : region.head.id }
        let readRoots: [Int] = hierarchy.roots.filter { (root: Int) -> Bool in held[root] != nil }
        let roots: OrderedSet<Int> = OrderedSet(readRoots + drawnRoots)
        var order: OrderedSet<Int> = []
        var walked: [Int: Int] = [:]
        var pending: [Int] = Array(roots.reversed())
        while let id = pending.popLast() {
            guard let element = held[id], order.append(id).inserted else { continue }
            let children: [Int] = element.children(paging: hierarchy.page).filter { child in held[child] != nil && walked[child] == nil && !roots.contains(child) }
            walked.merge(children.map { child in (child, id) }) { first, _ in first }
            pending += children.reversed()
        }
        let parents: [Int: Int] = held.compactMapValues { (element: Element) -> Int? in element.facts[.parent]?.element.flatMap { parent in held[parent]?.id } }
            .merging(walked) { stated, _ in stated }
        let kinds: [Int: Container.Kind] = held.compactMapValues { (element: Element) -> Container.Kind? in Container.Kind(element, root: roots.contains(element.id), in: hierarchy) }
        let lineage: [Int: (owner: Int?, inner: [Int])] = held.mapValues { (element: Element) -> (owner: Int?, inner: [Int]) in
            let inner: [Int] = Array(Swift.sequence(first: element.id) { child in parents[child] }.dropFirst().prefix(held.count).prefix(while: { (scope: Int) -> Bool in kinds[scope] == nil }))
            return (owner: parents[inner.last ?? element.id].flatMap { owner in kinds[owner].map { _ in owner } }, inner: inner)
        }
        let owners: [Int: Int] = lineage.compactMapValues(\.owner)
        let grouped: [Element] = order.compactMap { id in kinds[id] == nil ? held[id] : nil }
        let members: [Int: [Element]] = Dictionary(grouping: grouped) { (element: Element) -> Int in owners[element.id] ?? element.id }
        let containers: [(element: Element, kind: Container.Kind)] = held.values.compactMap { (element: Element) -> (place: Int, element: Element, kind: Container.Kind)? in
            kinds[element.id].map { kind in
                (place: order.firstIndex(of: element.id) ?? members[element.id]?.first.flatMap { member in order.firstIndex(of: member.id) } ?? order.count, element: element, kind: kind)
            }
        }
        .sorted { first, second in (first.place, first.element.id) < (second.place, second.element.id) }.map { entry in (element: entry.element, kind: entry.kind) }
        let siblings: [[Element]] = Array(Dictionary(grouping: containers.map(\.element)) { (element: Element) -> Int? in owners[element.id] }.values)
        let placed: [Int: Locator.Step] = Dictionary(
            uniqueKeysWithValues: siblings.flatMap { (group: [Element]) -> [(Int, Locator.Step)] in
                let keyed: [(role: NSAccessibility.Role, keys: [Locator.Step.Key])] = group.map { (sibling: Element) -> (role: NSAccessibility.Role, keys: [Locator.Step.Key]) in
                    sibling.identify(by: sibling.label, redacting: withheld)
                }
                return Array(zip(group.map(\.id), Locator.Step.distinguish(keyed)))
            }
        )
        let scopes: [(element: Element, kind: Container.Kind, locator: Locator)] = containers.map { element, kind in
            let chain: [Int] = Swift.sequence(first: element.id) { scope in owners[scope] }.prefix(held.count).reversed()
            let named: Locator? = chain.first.flatMap { root in under[root] }
            return (element, kind, chain.dropFirst(named == nil ? 0 : 1).compactMap { scope in placed[scope] }.reduce(named ?? Locator(steps: [])) { locator, step in locator.appending(step) })
        }
        let locators: [Int: Locator] = Dictionary(uniqueKeysWithValues: scopes.map { scope in (scope.element.id, scope.locator) })
        let unit = Regex {
            ZeroOrMore(.whitespace)
            FloatingPointFormatStyle<Double>(locale: locale)
            ZeroOrMore(.whitespace)
            CharacterClass(.digit, .whitespace, .anyOf(".,+-")).inverted
        }
        let measured: Set<Int> = Set(hierarchy.elements.compactMap { element in element.text(.value)?.prefixMatch(of: unit).map { _ in element.id } })
        let titles: Set<Int> = Set(hierarchy.elements.compactMap { element in element.facts[.titleUIElement]?.element.flatMap { title in title == parents[element.id] ? nil : title } })
        let truncated: Set<Int> = Set(hierarchy.truncated)
        let sections: [Int: String] = Dictionary(
            held.values.flatMap { (element: Element) -> [Fact] in element.facts[.sections]?.list ?? [] }.compactMap { (section: Fact) -> (Int, String)? in
                let fields: [String: Fact] = section.record ?? [:]
                return fields[sectionObjectKey]?.element.flatMap { object in fields[sectionDescriptionKey]?.text.map { name in (object, name) } }
            }
        ) { first, _ in first }
        let windowRows: [CGWindowID: InstanceState.Window] = Dictionary(hierarchy.windows.map { row in (row.number, row) }) { first, _ in first }
        let operable: [Element] = grouped.filter { member in !titles.contains(member.id) }
        let own: [Int: Control.Kind] = Dictionary(
            uniqueKeysWithValues: operable.compactMap { member in Control.Kind(member, measured: measured.contains(member.id)).map { kind in (member.id, kind) } }
        )
        let items: [(Int, Control.Kind)] = operable.filter { member in member.role == .list && own[member.id] == .multi }
            .flatMap { (member: Element) -> [Int] in member.children(paging: hierarchy.page) }.map { item in (item, Control.Kind.row) }
        let classes: [Int: Control.Kind] = own.merging(items) { kind, _ in kind }
        let marked: Set<Int> = Set(operable.filter { member in member.text(.value) != nil && !measured.contains(member.id) }.map(\.id))
        let tabs: [Int: Int] = Dictionary(
            operable.flatMap { (member: Element) -> [(Int, Int)] in
                let listed: [Element] = member.role == .tabGroup ? member.tabs(in: held) : []
                return listed.map { (tab: Element) -> (Int, Int) in (tab.id, member.id) }
            }
        ) { first, _ in first }
        let columns: [Int: [Element]] = Dictionary(grouping: operable.filter { member in member.role == .column }) { column in parents[column.id] ?? column.id }
        let headers: [Int: [Int: String]] = columns.mapValues { (columns: [Element]) -> [Int: String] in
            Dictionary(
                columns.compactMap { (column: Element) -> (Int, String)? in
                    column.facts[.index]?.integer.flatMap { index in
                        column.facts[.header]?.element.flatMap { header in held[header]?.label }.map { label in (index, label.text) }
                    }
                }
            ) { first, _ in first }
        }
        let headed: [Int: String] = Dictionary(
            uniqueKeysWithValues: operable.compactMap { (cell: Element) -> (Int, String)? in
                guard cell.role == .cell, let index = cell.facts[.columnIndexRange]?.range?.location, let table = parents[cell.id].flatMap({ row in parents[row] }) else { return nil }
                return headers[table]?[index].map { header in (cell.id, header) }
            }
        )
        let placements: [(element: Element, parent: Int?, consumer: Int?, column: String?)] = operable.map { member in
            let inner: [Int] = lineage[member.id]?.inner ?? []
            let parent: Int? = zip([member.id] + inner, inner).lazy.compactMap { (below: Int, scope: Int) -> Int? in
                classes[scope] == .row ? scope : held[below]?.role == .menu ? walked[below].flatMap { (opener: Int) -> Int? in classes[opener] == nil ? nil : opener } : nil
            }.first
            let consumer: Int? =
                inner.first { (scope: Int) -> Bool in
                    let role: NSAccessibility.Role? = held[scope]?.role
                    return classes[scope] == .choice && role != .tabGroup || role == .scrollBar || scope == parent && classes[member.id] == nil
                } ?? tabs[member.id]
            return (element: member, parent: parent, consumer: consumer, column: inner.lazy.compactMap { scope in headed[scope] }.first)
        }
        let columned: [Int: String] = Dictionary(uniqueKeysWithValues: placements.compactMap { entry in entry.column.map { column in (entry.element.id, column) } })
        let enclosed: [(element: Element, consumer: Int)] = placements.compactMap { entry in entry.consumer.map { consumer in (element: entry.element, consumer: consumer) } }
        let inside: [Int: [Element]] = Dictionary(grouping: enclosed, by: \.consumer).mapValues { pairs in pairs.map(\.element) }
        let parented: [(element: Element, parent: Int)] = placements.compactMap { entry in entry.parent.map { parent in (element: entry.element, parent: parent) } }
        let beneath: [Int: [Element]] = Dictionary(grouping: parented, by: \.parent).mapValues { pairs in pairs.map(\.element) }
        let parentOf: [Int: Int] = Dictionary(uniqueKeysWithValues: parented.map { entry in (entry.element.id, entry.parent) })
        let consumed: Set<Int> = Set(enclosed.map(\.element.id))
        let classified: [(element: Element, kind: Control.Kind)] = operable.compactMap { member in
            consumed.contains(member.id) ? nil : classes[member.id].map { kind in (element: member, kind: kind) }
        }
        let taken: Set<Int> = consumed.union(classified.map(\.element.id))
        let candidates: [Element] = classified.filter { entry in entry.element.statesSelection || entry.kind == .action && entry.element.role == .button }.map(\.element)
        let sets: [[Element]] = Dictionary(grouping: candidates) { (element: Element) -> Int in parents[element.id] ?? element.id }.values.flatMap { (siblings: [Element]) -> [[Element]] in
            Dictionary(grouping: siblings) { (sibling: Element) -> NSAccessibility.Role? in sibling.role }.values.filter { (set: [Element]) -> Bool in
                set.count > 1 && (set.first?.statesSelection == true || set.count(where: { (member: Element) -> Bool in marked.contains(member.id) }) == 1)
            }
        }
        let leaders: [Int: [Element]] = Dictionary(uniqueKeysWithValues: sets.compactMap { set in set.first.map { leader in (leader.id, set) } })
        let followers: Set<Int> = Set(sets.flatMap { set in set.dropFirst().map(\.id) })
        let entries: [(element: Element, kind: Control.Kind, set: [Element]?, label: Control.Label?)] = classified.compactMap { element, kind in
            guard !followers.contains(element.id) else { return nil }
            let caption: Control.Label? = element.caption(in: held)
            let fallback: [NSAccessibility.Attribute] =
                switch (kind, element.role) {
                    case (.row, _), (.label, _): []
                    case (.multi, _), (.region, _): [.help]
                    case (.action, .some(.staticText)): [.value, .help]
                    case (.action, _), (.toggle, _), (.choice, _), (.number, _), (.measure, _), (.text, _), (.color, _), (.date, _), (.item, _): [.help, .roleDescription]
                }
            let cell: Control.Label? = element.rowLabel(over: beneath[element.id] ?? [], in: held)
            let named: Control.Label? = kind == .label ? nil : element.label ?? caption ?? fallback.lazy.compactMap(element.labelled).first
            let label: Control.Label? = kind == .row ? cell : named
            return leaders[element.id].map { set in (element: element, kind: .choice, set: set, label: caption) } ?? (element: element, kind: kind, set: nil, label: label)
        }
        let addressed: [(owner: Int, element: Element, kind: Control.Kind, set: [Element]?, label: Control.Label?, locator: Locator)] = Dictionary(grouping: entries) { entry in
            owners[entry.element.id] ?? entry.element.id
        }
        .flatMap { owner, group -> [(owner: Int, element: Element, kind: Control.Kind, set: [Element]?, label: Control.Label?, locator: Locator)] in
            let counts: [Locator.Step: Int] = Dictionary(
                group.compactMap { entry -> (Locator.Step, Int)? in
                    entry.label.flatMap { label in Locator.Step.Key.label(folding: label.text) }.map { key in (Locator.Step(role: (entry.element.role ?? .unknown).rawValue, key: key), 1) }
                },
                uniquingKeysWith: +,
            )
            let named: [(element: Element, kind: Control.Kind, set: [Element]?, label: Control.Label?)] = group.map { element, kind, set, label in
                let key: Locator.Step.Key? = label.flatMap { label in .label(folding: label.text) }
                let shared: Bool = key.map { key in counts[Locator.Step(role: (element.role ?? .unknown).rawValue, key: key), default: 0] > 1 } == true
                return (element: element, kind: kind, set: set, label: shared ? element.labelled(.help) ?? label : label)
            }
            let steps: [Locator.Step] = Locator.Step.distinguish(
                named.map { entry -> (role: NSAccessibility.Role, keys: [Locator.Step.Key]) in
                    let keys: [Locator.Step.Key] = [entry.label.flatMap { label in Locator.Step.Key.label(folding: label.text)?.redacting(withheld) }].compactMap(\.self) + [.members]
                    return entry.set == nil ? entry.element.identify(by: entry.label, redacting: withheld) : (role: entry.element.role ?? .unknown, keys: keys)
                }
            )
            return zip(named, steps).compactMap { entry, step in
                locators[owner].map { container in (owner: owner, element: entry.element, kind: entry.kind, set: entry.set, label: entry.label, locator: container.appending(step)) }
            }
        }
        let refs: [Int: Int] = Dictionary(
            scopes.map { scope in (scope.element.id, intern(scope.locator)) } + addressed.map { entry in (entry.element.id, intern(entry.locator)) }
        ) { first, _ in first }
        let separators: Set<Int> = Set(
            operable.filter { (member: Element) -> Bool in
                member.role == NSAccessibility.Role.menuItem && member.label == nil && member.children.isEmpty && member.flag(NSAccessibility.Attribute.enabled) == false
            }.map(\.id)
        )
        let separated: Set<Int> = Set(
            Set(separators.compactMap { separator in parents[separator] }).compactMap { parent in held[parent]?.children }.flatMap { (siblings: [Int]) -> [Int] in
                zip(siblings, siblings.dropFirst()).compactMap { (before: Int, after: Int) -> Int? in separators.contains(before) ? after : nil }
            }
        )
        let masks: [(mask: AXMenuItemModifiers, modifier: Modifier)] = [(.shift, .shift), (.option, .option), (.control, .control), (functionModifier, .function)]
        let built: [(owner: Int, control: Control, located: [(ref: Int, element: Int)])] = addressed.map { owner, element, kind, set, label, locator in
            let menus: [Element] = element.children.compactMap { child in held[child] }
            let opened: (ref: Int, element: Int)? = zip(
                menus,
                Locator.Step.distinguish(menus.map { (menu: Element) -> (role: NSAccessibility.Role, keys: [Locator.Step.Key]) in menu.identify(by: menu.label, redacting: withheld) }),
            )
            .first { (menu: Element, _: Locator.Step) -> Bool in menu.role == .menu }.map { (menu: Element, keyed: Locator.Step) -> (ref: Int, element: Int) in
                (ref: intern(locator.appending(keyed)), element: menu.id)
            }
            let opens: Int? = opened?.ref
            let disclosable: Bool = beneath[element.id]?.contains { cell in cell.role == .disclosureTriangle } == true
            let role: NSAccessibility.Role = element.role ?? .unknown
            let opensMenu: Bool = opens != nil || role == .popUpButton || role == .comboBox || role == .menuButton
            let controlsOther: Bool = element.facts[.linkedUIElements]?.elements.isEmpty == false
            let expandable: Bool = opensMenu || controlsOther || kind == .row || role == .disclosureTriangle
            let disclosing: Bool? = kind == .row ? element.flag(.disclosing).flatMap { (open: Bool) -> Bool? in open || disclosable ? open : nil } : nil
            let listed: [Element] =
                switch (set, role) {
                    case (.some(let members), _): members
                    case (.none, .tabGroup): element.tabs(in: held)
                    case (.none, .radioGroup): element.children.compactMap { child in held[child] }
                    case (.none, .popUpButton), (.none, .comboBox):
                        (inside[element.id] ?? []).filter { option in option.children.isEmpty && option.role != .button && option.optionText != nil }
                    case (.none, _): []
                }
            let optionRefs: [Int] = Locator.Step.distinguish(
                listed.map { option in (role: option.role ?? .unknown, keys: [option.optionText.flatMap(Locator.Step.Key.label(folding:))?.redacting(withheld)].compactMap(\.self)) }
            ).map { step in intern(locator.appending(step)) }
            let area: Element? = parents[element.id].flatMap { parent in held[parent] }.flatMap { parent in parent.role == .scrollArea ? parent : nil }
            let room: (content: CGSize, shown: CGSize)? = area.flatMap { (area: Element) -> (content: CGSize, shown: CGSize)? in
                guard let content = area.facts[.contentSize]?.size, let shown = area.frame?.size else { return nil }
                return (content, shown)
            }
            let bars: [Double?] = [(NSAccessibility.Attribute.horizontalScrollBar, \CGSize.width), (.verticalScrollBar, \CGSize.height)].map {
                (attribute: NSAccessibility.Attribute, axis: KeyPath<CGSize, CGFloat>) -> Double? in
                guard room.map({ (room: (content: CGSize, shown: CGSize)) -> Bool in room.content[keyPath: axis] > room.shown[keyPath: axis] }) != false else { return nil }
                return area?.facts[attribute]?.element.flatMap { (bar: Int) -> Double? in held[bar]?.facts[.value]?.number }
            }
            let universal: [NSAccessibility.Action] = [.raise, .scrollToVisibleAction]
            let unstated: Set<NSAccessibility.Action> = kind.defaultActions.union(opensMenu ? universal : universal + [.showMenu])
            let stated: [NSAccessibility.Action] = element.actions.filter { (action: NSAccessibility.Action) -> Bool in !unstated.contains(action) }
            let actions: [String] = stated.map { (action: NSAccessibility.Action) -> String in element.descriptions[action] ?? action.rawValue }
            let ranges: [Fact] = element.facts[.selectedTextRanges]?.list ?? element.facts[.selectedTextRange].map { (range: Fact) -> [Fact] in [range] } ?? []
            let characters: Int = element.facts[.numberOfCharacters]?.integer ?? Int.max
            let textRanges: [Control.TextRange] = ranges.compactMap { (fact: Fact) -> Control.TextRange? in
                fact.range.flatMap { (range: (location: Int, length: Int)) -> Control.TextRange? in
                    let stated: Bool = range.location >= 0 && range.location != NSNotFound && range.length >= 0 && range.length <= characters - range.location
                    return stated ? Control.TextRange(location: range.location, length: range.length) : nil
                }
            }
            let rowCount: Int? = element.facts[NSAccessibility.Attribute(rawValue: kAXARIARowCountAttribute)]?.integer.flatMap { (count: Int) -> Int? in count >= 0 ? count : nil }
            let options: [Control.Option] = zip(listed, optionRefs).compactMap { option, ref in
                option.optionText.map { text in Control.Option(label: text, ref: ref, help: option.text(.help)) }
            }
            let selection: Element? = listed.first { (option: Element) -> Bool in
                option.statesSelection ? option.facts[.value]?.number == 1 || option.flag(.selected) == true : marked.contains(option.id)
            }
            let chosen: Element? =
                switch (set, role) {
                    case (.none, .tabGroup): element.facts[.value]?.element.flatMap { tab in held[tab] } ?? selection
                    case (.some, _), (.none, .radioGroup): selection
                    case (.none, _): nil
                }
            let read: Fact? = element.facts[.value].flatMap { fact in fact.elements.isEmpty ? fact : nil }
            let value: Fact? =
                switch (kind, chosen) {
                    case (.choice, .some(let option)): option.optionText.map(Fact.text(value:))
                    case (.text, _) where element.subrole == .secureTextField: nil
                    case (.toggle, _), (.choice, _), (.number, _), (.measure, _), (.color, _), (.date, _), (.text, _), (.label, _): read
                    case (.row, _), (.item, _): element.facts[.url]
                    case (.action, _), (.multi, _), (.region, _): nil
                }
            let selected: Control.Evidence? =
                switch (kind, set?.first?.statesSelection) {
                    case (.choice, false): .marked
                    case (.choice, _) where value != nil: .attribute
                    case (.row, _) where element.flag(.selected) == true: .attribute
                    case (_, _): nil
                }
            let range = Control.Range(
                minimum: element.facts[.minValue]?.number,
                maximum: element.facts[.maxValue]?.number,
                step: element.facts[.valueIncrement]?.number,
                wraps: element.flag(NSAccessibility.Attribute(rawValue: kAXValueWrapsAttribute)),
            )
            let mask = AXMenuItemModifiers(rawValue: UInt32(clamping: element.facts[NSAccessibility.Attribute(rawValue: kAXMenuItemCmdModifiersAttribute)]?.integer ?? 0))
            let key: Key? =
                element.facts[NSAccessibility.Attribute(rawValue: kAXMenuItemCmdGlyphAttribute)]?.integer.flatMap(Key.Special.init(glyph:)).map(Key.special)
                ?? element.facts[NSAccessibility.Attribute(rawValue: kAXMenuItemCmdVirtualKeyAttribute)]?.integer.flatMap { code in CGKeyCode(exactly: code) }.map(Key.code)
                ?? element.text(NSAccessibility.Attribute(rawValue: kAXMenuItemCmdCharAttribute)).flatMap(\.first).map(Key.character)
            let modifiers: [Modifier] = (mask.contains(.noCommand) ? [] : [.command]) + masks.filter { pair in mask.contains(pair.mask) }.map(\.modifier)
            let frames: [CGRect] = (set ?? [element]).compactMap { (shown: Element) -> CGRect? in
                let ancestors: [Int] = Array(Swift.sequence(first: shown.id) { (id: Int) -> Int? in parents[id] }.dropFirst().prefix(held.count))
                let areas: [CGRect] = ancestors.compactMap { (id: Int) -> CGRect? in held[id].flatMap { (scope: Element) -> CGRect? in scope.role == .scrollArea ? scope.frame : nil } }
                let visible: CGRect? = shown.frame.map { (frame: CGRect) -> CGRect in areas.reduce(frame) { (cut: CGRect, area: CGRect) -> CGRect in cut.intersection(area) } }
                return visible.flatMap { (frame: CGRect) -> CGRect? in frame.isEmpty ? nil : frame }
            }
            let inputs: [String] = element.inputLabels.filter { text in text != label?.text }
            let primary: Int? = element.facts[NSAccessibility.Attribute(rawValue: kAXMenuItemPrimaryUIElementAttribute)]?.element.flatMap { (item: Int) -> Int? in
                item == element.id ? nil : refs[item]
            }
            let control = Control(
                ref: intern(locator),
                locator: locator,
                kind: kind,
                role: role,
                subrole: element.subrole,
                group: role == .group ? true : nil,
                label: label,
                labels: inputs.isEmpty ? nil : inputs,
                section: Swift.sequence(first: element.id) { child in parents[child] }.prefix(held.count).prefix { scope in scope != parentOf[element.id] }.lazy.compactMap { scope in sections[scope] }
                    .first,
                value: value,
                settable: element.settable,
                enabled: element.flag(.enabled),
                focused: element.flag(.focused) == true || hierarchy.focused == element.id ? true : nil,
                selected: selected,
                help: set == nil ? element.text(.help) : nil,
                frame: frames.first.map { first in frames.dropFirst().reduce(first) { union, frame in union.union(frame) } },
                positional: locator.positional,
                options: options.isEmpty ? nil : options,
                range: range.minimum == nil && range.maximum == nil && range.step == nil && range.wraps == nil ? nil : range,
                mark: kind == .item ? element.text(NSAccessibility.Attribute(rawValue: kAXMenuItemMarkCharAttribute)) : nil,
                shortcut: kind == .item ? key.map { key in Control.Shortcut(key: key, modifiers: modifiers) } : nil,
                keyEquivalent: element.text(keyEquivalentAttribute),
                opens: opens,
                separated: separated.contains(element.id) ? true : nil,
                alternate: primary,
                placeholder: element.text(.placeholderValue),
                level: kind == .row ? element.facts[.disclosureLevel]?.integer : nil,
                index: kind == .row ? element.facts[.index]?.integer : nil,
                parent: parentOf[element.id].flatMap { parent in refs[parent] },
                expanded: expandable ? element.flag(.expanded) ?? disclosing : nil,
                actions: actions.isEmpty ? nil : actions,
                alternateUIVisible: element.actions.contains(.showAlternateUI) ? element.flag(.alternateUIVisible) : nil,
                disclosedBy: element.facts[.disclosedByRow]?.element.flatMap { row in refs[row] },
                total: kind == .multi ? rowCount ?? element.facts[.rows]?.list?.count : nil,
                sort: Control.Sort(element.text(.sortDirection).map(NSAccessibility.SortDirectionValue.init(rawValue:))),
                column: columned[element.id],
                scroll: area.map { area in Control.Scroll(contentSize: area.facts[.contentSize]?.size, horizontalScrollBar: bars[0], verticalScrollBar: bars[1]) },
                selectedTextRanges: textRanges.isEmpty ? nil : textRanges,
                numberOfCharacters: element.facts[.numberOfCharacters]?.integer,
                insertionPointLineNumber: element.facts[.insertionPointLineNumber]?.integer.flatMap { line in line == NSNotFound ? nil : line },
                runs: hierarchy.runs[element.id],
                invalid: element.text(NSAccessibility.Attribute(rawValue: kAXInvalidAttribute)).flatMap(Control.Invalid.init(rawValue:)),
                required: element.flag(.required),
                current: element.text(NSAccessibility.Attribute(rawValue: kAXARIACurrentAttribute)).flatMap(Control.Current.init(rawValue:)),
            )
            return (
                owner: owner, control: control,
                located: [(ref: control.ref, element: element.id)] + zip(optionRefs, listed.map(\.id)).map { ref, member in (ref: ref, element: member) } + [opened].compactMap(\.self),
            )
        }
        let controls: [Int: [Control]] = Dictionary(grouping: built, by: \.owner).mapValues { entries in entries.map(\.control) }
        let assembled: [Container] = scopes.map { element, kind, locator in
            let inner: [Element] = members[element.id] ?? []
            let frame: CGRect? = element.frame.flatMap { frame in frame.isEmpty ? nil : frame }
            let closed: Bool = kind == .menu && frame == nil
            let chain: [Int] = Array(Swift.sequence(first: element.id) { (scope: Int) -> Int? in owners[scope] }.prefix(held.count))
            let owned: CGWindowID? = chain.lazy.compactMap { (scope: Int) -> CGWindowID? in held[scope]?.window }.first
            let menuRows: [InstanceState.Window] =
                frame.map { (frame: CGRect) -> [InstanceState.Window] in
                    hierarchy.windows.filter { (row: InstanceState.Window) -> Bool in row.onScreen && row.band == .popUpMenu && row.frame.contains(frame) }
                } ?? []
            let enclosing: InstanceState.Window? = menuRows.min { (first: InstanceState.Window, second: InstanceState.Window) -> Bool in
                first.frame.width * first.frame.height < second.frame.width * second.frame.height
            }
            let window: CGWindowID? = owned ?? enclosing?.number
            let row: InstanceState.Window? = window.flatMap { number in windowRows[number] }
            let title: String? = element.label?.text
            let modal: Bool = element.flag(.modal) == true
            let shownText: [String] = inner.filter { (member: Element) -> Bool in member.role == .staticText && !titles.contains(member.id) && !taken.contains(member.id) }
                .compactMap { (member: Element) -> String? in
                    member.text(.value).flatMap { (line: String) -> String? in
                        line == title || line.unicodeScalars.allSatisfy { scalar in scalar.properties.isWhitespace || scalar.properties.generalCategory == .privateUse } ? nil : line
                    }
                }
            let cut: Bool = truncated.contains(element.id) || inner.contains { (member: Element) -> Bool in truncated.contains(member.id) }
            let edited: Bool? = element.facts[.closeButton]?.element.flatMap { (button: Int) -> Bool? in held[button]?.flag(.edited) }
            let buttons: [Int] = [NSAccessibility.Attribute.closeButton, .minimizeButton, .zoomButton, .fullScreenButton].compactMap { (attribute: NSAccessibility.Attribute) -> Int? in
                element.facts[attribute]?.element.flatMap { button in refs[button] }
            }
            return Container(
                ref: intern(locator),
                locator: locator,
                kind: kind,
                title: title,
                help: element.text(.help),
                document: element.text(.document).flatMap(URL.init(string:)),
                edited: edited,
                fullScreen: element.flag(.fullScreen),
                loaded: element.flag(NSAccessibility.Attribute(rawValue: kAXLoadedAttribute)),
                loadingProgress: element.facts[NSAccessibility.Attribute(rawValue: kAXLoadingProgressAttribute)]?.number,
                window: window,
                frame: frame,
                layer: row?.layer,
                closed: closed,
                modal: modal,
                asking: modal || kind.asking(modal: modal) || row?.remote != nil,
                focused: element.flag(.focused) ?? element.flag(.main),
                parent: owners[element.id].flatMap { owner in refs[owner] },
                default: element.facts[.defaultButton]?.element.flatMap { button in refs[button] },
                cancel: element.facts[.cancelButton]?.element.flatMap { button in refs[button] },
                close: element.facts[.closeButton]?.element.flatMap { button in refs[button] },
                windowButtons: buttons.isEmpty ? nil : buttons,
                text: shownText,
                truncated: cut,
                unreadable: regionHeads.contains(element.id),
                controls: controls[element.id] ?? [],
            )
        }
        let shownElements: [Element] = regions.flatMap { (region: (head: Element, members: [Element], hosted: Bool)) -> [Element] in
            region.hosted ? region.members : [region.head] + region.members
        }
        let shown: Set<Int> = Set(shownElements.map(\.id))
        let located: [(ref: Int, element: Int)] = scopes.map { scope in (ref: intern(scope.locator), element: scope.element.id) } + built.flatMap(\.located)
        self.init(
            sequence: sequence,
            containers: assembled,
            located: Dictionary(located.filter { entry in !shown.contains(entry.element) }.map { entry in (entry.ref, entry.element) }) { first, _ in first },
            drawn: Dictionary(
                located.compactMap { entry -> (Int, (window: CGWindowID, frame: CGRect))? in
                    guard shown.contains(entry.element), let element = held[entry.element], let window = element.window, let frame = element.frame else { return nil }
                    return (entry.ref, (window: window, frame: frame))
                }
            ) { first, _ in first },
        )
    }
}
