package import AppKit
import ApplicationServices
import CasePathsCore
import CoreGraphics
import Encoding
import Foundation
import OrderedCollections
import RegexBuilder
import SPI.AppKit
import SPI.HIServices
import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

struct AccessibilitySnapshot: Sendable {
    struct Page: Sendable {
        let collection: Int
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
    var recognized: [CGWindowID: [RecognizedText]] = [:]
    var runs: [Int: [Control.Run]] = [:]
    var page: Page?

    var described: Set<CGWindowID> {
        let read: Set<Int> = Set(elements.map(\.id))
        let cut: Set<Int> = Set(truncated)
        return Set(elements.compactMap { element in cut.contains(element.id) || element.children.contains(where: read.contains) ? element.window : nil })
    }

    var opaqueContainers: [CGWindowID: Int] { opaqueContainers(excluding: described) }

    func opaqueContainers(excluding described: Set<CGWindowID>) -> [CGWindowID: Int] {
        Dictionary(elements.compactMap { element in element.window.flatMap { window in described.contains(window) ? nil : (window, element.id) } }) { first, _ in first }
    }

    fileprivate func undescribed(excluding described: Set<CGWindowID>, opaque: [CGWindowID: Int]) -> [InstanceState.Window] {
        let mainMenuLevel: CGWindowLevel = CGWindowLevelForKey(.mainMenuWindow)
        let popUpMenuLevel: CGWindowLevel = CGWindowLevelForKey(.popUpMenuWindow)
        return windows.filter { row in
            row.onScreen && !described.contains(row.number) && (row.container == nil || opaque[row.number] != nil)
                && (row.layer < mainMenuLevel || row.layer == popUpMenuLevel)
        }
    }

    fileprivate static func isPopUpLevel(_ layer: CGWindowLevel) -> Bool {
        layer == CGWindowLevelForKey(.modalPanelWindow) || layer == CGWindowLevelForKey(.popUpMenuWindow)
    }

    var popUpWindows: [InstanceState.Window] {
        let described: Set<CGWindowID> = self.described
        return undescribed(excluding: described, opaque: opaqueContainers(excluding: described)).filter { row in Self.isPopUpLevel(row.layer) }
    }
}

struct Control: Encodable, Equatable, Sendable {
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
                case .toggle, .choice, .number, .measure, .color, .date: true
                case .action, .collection, .row, .text, .item, .region, .label: false
            }
        }

        var holdsValueAttribute: Bool {
            switch self {
                case .toggle, .number, .measure, .text, .color, .date, .label: true
                case .action, .choice, .collection, .row, .item, .region: false
            }
        }

        var defaultActions: Set<NSAccessibility.Action> {
            switch self {
                case .action, .collection, .row, .region: [.press, .pick, .confirm]
                case .text, .label: [.press, .pick]
                case .item: [.press, .pick, .confirm, .cancel]
                case .toggle, .choice, .number, .measure, .color, .date: [.press, .pick, .confirm, .increment, .decrement]
            }
        }

        private static let roles: [NSAccessibility.Role: Self] = [
            .menuBarItem: .item, .menuItem: .item, .checkBox: .toggle, .radioButton: .toggle, .disclosureTriangle: .toggle, .textField: .text, .textArea: .text, .popUpButton: .choice,
            .comboBox: .choice, .radioGroup: .choice, .tabGroup: .choice, .table: .collection, .outline: .collection, .list: .collection, .browser: .collection, .grid: .collection, .row: .row,
            .slider: .number, .incrementor: .number, .valueIndicator: .number, .levelIndicator: .number, .progressIndicator: .number, .busyIndicator: .number, .relevanceIndicator: .number,
            .splitter: .number, .colorWell: .color, .dateField: .date, .timeField: .date, .dateTimeAreaRole: .date, .menuButton: .action,
        ]

        private static let subroles: [NSAccessibility.Subrole: Self] = [.switch: .toggle, .toggle: .toggle, .searchField: .text, .secureTextField: .text]

        init?(_ element: Element, measured: Bool) {
            let role: NSAccessibility.Role = element.role ?? .unknown
            let value: AttributeValue? = element.values[.value]
            let bare: Bool = element.children.isEmpty && value == nil && element.label == nil && element.frame != nil && element.actions.allSatisfy { action in action == .showMenu }
            let subrole: Self? = element.subrole.flatMap { subrole in Self.subroles[subrole] }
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

        init?(_ element: Element) {
            minimum = element.values[.minValue]?.number
            maximum = element.values[.maxValue]?.number
            step = element.values[.valueIncrement]?.number
            wraps = element.flag(.valueWraps)
            guard minimum != nil || maximum != nil || step != nil || wraps != nil else { return nil }
        }
    }

    struct Shortcut: Encodable, Equatable, Sendable {
        let key: Key
        let modifiers: [Modifier]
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
        let attributes: [String: AttributeValue]
        let frame: CGRect?

        func referring(to refs: [Int: Int], in held: [Int: Element]) -> Self {
            let attachment: Element? = attributes[NSAttributedString.Key.accessibilityAttachment.rawValue]?.element.flatMap { (id: Int) -> Element? in held[id] }
            return Self(
                range: range,
                text: text,
                attributes: attributes.compactMapValues { (value: AttributeValue) -> AttributeValue? in value.referring(to: refs) },
                frame: frame ?? attachment?.frame,
            )
        }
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
    var value: AttributeValue?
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
    let opens: Int?
    let opensPopup: Bool?
    let popup: Popup?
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
        case ref, locator, kind, group, label, labels, section, value, enabled, focused, selected, help, frame, positional, range, mark, shortcut, opens, opensPopup, popup, separated,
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

        var isPrompting: Bool { self == .sheet || self == .prompt }

        private static let roles: [NSAccessibility.Role: Self] = [
            .menuBar: .menuBar, .menu: .menu, .sheet: .sheet, .popover: .popover, .drawer: .drawer, .toolbar: .toolbar, .webAreaRole: .web, .layoutArea: .panel,
        ]

        private static let subroles: [NSAccessibility.Subrole: Self] = [
            .dialog: .dialog, .systemDialog: .dialog, .applicationDialog: .dialog,
            .applicationAlertDialog: .dialog, .floatingWindow: .panel, .systemFloatingWindow: .panel,
        ]

        init?(_ element: Element, root: Bool, in snapshot: AccessibilitySnapshot) {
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

package struct InterfaceTree: Encodable, Sendable {
    package enum ReadScope: TaggedDecoding, Sendable {
        package enum Tag: String, Decodable, Sendable {
            case application, container, menu, rows, text, menus
        }

        private enum CodingKeys: CodingKey {
            case ref, from, count
        }

        case application
        case container(ref: Int)
        case menu(ref: Int)
        case rows(ref: Int, from: Int, count: Int)
        case text(ref: Int)
        case menus

        package init(tag: Tag, from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            self =
                switch tag {
                    case .application: .application
                    case .container: try .container(ref: fields.decode(Int.self, forKey: .ref))
                    case .menu: try .menu(ref: fields.decode(Int.self, forKey: .ref))
                    case .rows: try .rows(ref: fields.decode(Int.self, forKey: .ref), from: fields.decode(Int.self, forKey: .from), count: fields.decode(Int.self, forKey: .count))
                    case .text: try .text(ref: fields.decode(Int.self, forKey: .ref))
                    case .menus: .menus
                }
        }
    }

    package struct CachedContainers: Decodable, Sendable {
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
            switch self {
                case .container(let held, let children):
                    try fields.encode("container", forKey: .tag)
                    try held.encode(to: encoder)
                    try fields.encode(children, forKey: .children)
                case .control(let held, let children):
                    try fields.encode("control", forKey: .tag)
                    try held.encode(to: encoder)
                    try fields.encode(children, forKey: .children)
                case .option(let held):
                    try fields.encode("option", forKey: .tag)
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

    package func encode(to encoder: any Encoder) throws {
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
                if each.kind == .row, let last = runs.indices.last, runs[last].held.kind == .collection { runs[last].rows.append(each) } else { runs.append((held: each, rows: [])) }
            }
            return .container(held, children: runs.map { run in control(run.held, cells: cells, rows: run.rows) } + (nested[held.ref] ?? []).map(container))
        }
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(sequence, forKey: .sequence)
        try fields.encode(roots.map(container), forKey: .elements)
        try fields.encodeIfPresent(pointer, forKey: .pointer)
    }
}

extension InterfaceTree {
    private struct SynthesizedRegion {
        let head: Element
        let members: [Element]
        let hosted: Bool
    }

    private struct Hierarchy {
        let walked: [Int: Int]
        let parents: [Int: Int]
        let lineage: [Int: (owner: Int?, inner: [Int])]
        let owners: [Int: Int]
        let contents: [Element]
        let members: [Int: [Element]]
        let scopes: [(element: Element, kind: Container.Kind, locator: Locator, ref: Int)]
        let locators: [Int: Locator]
    }

    private static let unitRegexCache: Mutex<[String: Regex<Substring>]> = Mutex([:])

    init(_ snapshot: AccessibilitySnapshot, sequence: Int, under: [Int: Locator] = [:], locale: Locale = .autoupdatingCurrent, ref intern: (Locator) -> Int) {
        let read: [Int: Element] = Dictionary(snapshot.elements.map { element in (element.id, element) }) { first, _ in first }
        let (regions, held, roots) = Self.synthesizeDrawnElements(snapshot: snapshot, read: read)
        let withheld: (String) -> URL? = Self.buildRedactionMatcher(snapshot: snapshot, held: held)
        let hierarchy: Hierarchy = Self.walkHierarchy(roots: roots, held: held, snapshot: snapshot, under: under, withheld: withheld, intern: intern)
        let built = Self.buildControls(snapshot: snapshot, held: held, hierarchy: hierarchy, locale: locale, withheld: withheld, intern: intern)
        let heads: Set<Int> = Set(regions.map(\.head.id))
        let assembled: [Container] = Self.buildContainers(
            snapshot: snapshot,
            held: held,
            hierarchy: hierarchy,
            refs: built.refs,
            titles: built.titles,
            taken: built.taken,
            heads: heads,
            controls: built.byOwner,
        )
        let shownElements: [Element] = regions.flatMap { region in region.hosted ? region.members : [region.head] + region.members }
        let shown: Set<Int> = Set(shownElements.map(\.id))
        let located: [(ref: Int, element: Int)] = hierarchy.scopes.map { scope in (ref: scope.ref, element: scope.element.id) } + built.located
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

    private static func synthesizeDrawnElements(
        snapshot: AccessibilitySnapshot,
        read: [Int: Element],
    ) -> (regions: [SynthesizedRegion], held: [Int: Element], roots: OrderedSet<Int>) {
        let described: Set<CGWindowID> = snapshot.described
        let opaque: [CGWindowID: Int] = snapshot.opaqueContainers(excluding: described)
        let undescribed: [InstanceState.Window] = snapshot.undescribed(excluding: described, opaque: opaque)
        let popUps: Set<CGWindowID> = Set(undescribed.filter { row in AccessibilitySnapshot.isPopUpLevel(row.layer) }.map(\.number))
        let geometry = { (frame: CGRect) -> [NSAccessibility.Attribute: AttributeValue] in [.position: .point(value: frame.origin), .size: .size(value: frame.size)] }
        let regions: [SynthesizedRegion] = undescribed.map { row in
            let id: Int = ~(Int(row.number) << 32)
            let menu: Bool = popUps.contains(row.number)
            let items: [RecognizedText] = (menu ? snapshot.recognized[row.number] ?? [] : [])
                .filter { line in !line.trailing }
                .sorted { first, second in (first.frame.minY, first.frame.minX) < (second.frame.minY, second.frame.minX) }
            let shown: [Element] =
                menu
                ? items.enumerated().map { offset, line in
                    Element(
                        id: id - 1 - offset,
                        values: geometry(line.frame).merging([.role: .text(value: NSAccessibility.Role.menuItem.rawValue), .enabled: .bool(value: line.enabled)]) { _, stated in stated },
                        actions: [],
                        window: row.number,
                        descriptions: [:],
                        settable: nil,
                        rows: nil,
                        recognized: line,
                    )
                }
                : [Element(id: id - 1, values: geometry(row.frame), actions: [], window: row.number, descriptions: [:], settable: nil, rows: nil)]
            let content: [NSAccessibility.Attribute: AttributeValue] = [.children: .list(values: shown.map { member in .element(id: member.id) })]
            let window: [NSAccessibility.Attribute: AttributeValue?] = [
                .role: .text(value: (menu ? NSAccessibility.Role.menu : .window).rawValue),
                .title: row.title.map(AttributeValue.text(value:)),
                .position: .point(value: row.frame.origin),
                .size: .size(value: row.frame.size),
            ]
            let host: Element? = opaque[row.number].flatMap { host in read[host] }
            let synthetic = Element(
                id: id,
                values: window.compactMapValues(\.self).merging(content) { stated, _ in stated },
                actions: [],
                window: row.number,
                descriptions: [:],
                settable: nil,
                rows: nil,
            )
            let head: Element =
                host.map { host in
                    var hosted: Element = host
                    hosted.values.merge(content) { _, drawn in drawn }
                    return hosted
                } ?? synthetic
            return SynthesizedRegion(head: head, members: shown, hosted: host != nil)
        }
        let drawnElements: [Element] = regions.flatMap { region in [region.head] + region.members }
        let held: [Int: Element] = read.merging(drawnElements.map { element in (element.id, element) }) { _, drawn in drawn }
        let roots: OrderedSet<Int> = OrderedSet(snapshot.roots.filter { root in held[root] != nil } + regions.compactMap { region in region.hosted ? nil : region.head.id })
        return (regions, held, roots)
    }

    private static func buildRedactionMatcher(snapshot: AccessibilitySnapshot, held: [Int: Element]) -> (String) -> URL? {
        func words(_ text: String) -> [Substring] {
            text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).split { character in !character.isLetter && !character.isNumber }
        }
        let home: URL = .homeDirectory
        let allDocuments: OrderedSet<URL> = OrderedSet(snapshot.documents + held.values.compactMap { element in element.text(.document).flatMap(URL.init(string:)) })
        let names: [(text: String, url: URL)] =
            allDocuments.flatMap { url in [(text: url.lastPathComponent, url: url), (text: url.deletingPathExtension().lastPathComponent, url: url)] }
            + [home.lastPathComponent, NSUserName(), NSFullUserName()].map { name in (text: name, url: home) }
        let places: [(words: [Substring], url: URL)] = names.map { name in (words: words(name.text), url: name.url) }.filter { place in !place.words.isEmpty }
            .sorted { first, second in first.words.count > second.words.count }
        return { text in
            let shown: [Substring] = words(text)
            return places.first { place in shown.contains(place.words) }?.url
        }
    }

    private static func walkHierarchy(
        roots: OrderedSet<Int>,
        held: [Int: Element],
        snapshot: AccessibilitySnapshot,
        under: [Int: Locator],
        withheld: (String) -> URL?,
        intern: (Locator) -> Int,
    ) -> Hierarchy {
        var order: OrderedSet<Int> = []
        var walked: [Int: Int] = [:]
        var pending: [Int] = Array(roots.reversed())
        while let id = pending.popLast() {
            guard let element = held[id], order.append(id).inserted else { continue }
            let children: [Int] = element.children(paging: snapshot.page).filter { child in held[child] != nil && walked[child] == nil && !roots.contains(child) }
            walked.merge(children.map { child in (child, id) }) { first, _ in first }
            pending += children.reversed()
        }
        let parents: [Int: Int] = held.compactMapValues { element in element.values[.parent]?.element.flatMap { parent in held[parent]?.id } }.merging(walked) { stated, _ in stated }
        let kinds: [Int: Container.Kind] = held.compactMapValues { element in Container.Kind(element, root: roots.contains(element.id), in: snapshot) }
        let lineage: [Int: (owner: Int?, inner: [Int])] = held.mapValues { element in
            let inner: [Int] = Array(Swift.sequence(first: element.id) { child in parents[child] }.dropFirst().prefix(held.count).prefix(while: { scope in kinds[scope] == nil }))
            return (owner: parents[inner.last ?? element.id].flatMap { owner in kinds[owner].map { _ in owner } }, inner: inner)
        }
        let owners: [Int: Int] = lineage.compactMapValues(\.owner)
        let contents: [Element] = order.compactMap { id in kinds[id] == nil ? held[id] : nil }
        let members: [Int: [Element]] = Dictionary(grouping: contents) { element in owners[element.id] ?? element.id }
        let containers: [(element: Element, kind: Container.Kind)] = held.values.compactMap { element -> (place: Int, element: Element, kind: Container.Kind)? in
            kinds[element.id].map { kind in
                (place: order.firstIndex(of: element.id) ?? members[element.id]?.first.flatMap { member in order.firstIndex(of: member.id) } ?? order.count, element: element, kind: kind)
            }
        }
        .sorted { first, second in (first.place, first.element.id) < (second.place, second.element.id) }.map { entry in (element: entry.element, kind: entry.kind) }
        let siblingContainers: [[Element]] = Array(Dictionary(grouping: containers.map(\.element)) { element in owners[element.id] }.values)
        let placed: [Int: Locator.Step] = Dictionary(
            uniqueKeysWithValues: siblingContainers.flatMap { group in
                Array(zip(group.map(\.id), Locator.Step.distinguish(group.map { sibling in sibling.identify(by: sibling.label, withholding: withheld) })))
            }
        )
        let scopes: [(element: Element, kind: Container.Kind, locator: Locator, ref: Int)] = containers.map { element, kind in
            let chain: [Int] = Swift.sequence(first: element.id) { scope in owners[scope] }.prefix(held.count).reversed()
            let named: Locator? = chain.first.flatMap { root in under[root] }
            let locator: Locator = chain.dropFirst(named == nil ? 0 : 1).compactMap { scope in placed[scope] }.reduce(named ?? Locator(steps: [])) { locator, step in locator.appending(step) }
            return (element: element, kind: kind, locator: locator, ref: intern(locator))
        }
        let locators: [Int: Locator] = Dictionary(uniqueKeysWithValues: scopes.map { scope in (scope.element.id, scope.locator) })
        return Hierarchy(walked: walked, parents: parents, lineage: lineage, owners: owners, contents: contents, members: members, scopes: scopes, locators: locators)
    }

    private static func buildControls(
        snapshot: AccessibilitySnapshot,
        held: [Int: Element],
        hierarchy: Hierarchy,
        locale: Locale,
        withheld: (String) -> URL?,
        intern: (Locator) -> Int,
    ) -> (refs: [Int: Int], titles: Set<Int>, taken: Set<Int>, byOwner: [Int: [Control]], located: [(ref: Int, element: Int)]) {
        let parents: [Int: Int] = hierarchy.parents
        let owners: [Int: Int] = hierarchy.owners
        let titles: Set<Int> = Set(snapshot.elements.compactMap { element in element.values[.titleUIElement]?.element.flatMap { title in title == parents[element.id] ? nil : title } })
        let operable: [Element] = hierarchy.contents.filter { member in !titles.contains(member.id) }
        let unit: Regex<Substring> = Self.unitRegexCache.withLock { cache in
            if let existing = cache[locale.identifier] { return existing }
            let pattern = Regex {
                ZeroOrMore(.whitespace)
                FloatingPointFormatStyle<Double>(locale: locale)
                ZeroOrMore(.whitespace)
                CharacterClass(.digit, .whitespace, .anyOf(".,+-")).inverted
            }
            cache[locale.identifier] = pattern
            return pattern
        }
        let measured: Set<Int> = Set(snapshot.elements.compactMap { element in element.text(.value)?.prefixMatch(of: unit).map { _ in element.id } })
        let sectionPairs: [(Int, String)] = held.values.flatMap { element -> [AttributeValue] in element.values[.sections]?.list ?? [] }.compactMap { section -> (Int, String)? in
            guard let fields = section.record, let object = fields[sectionObjectKey]?.element, let name = fields[sectionDescriptionKey]?.text else { return nil }
            return (object, name)
        }
        let sections: [Int: String] = Dictionary(sectionPairs) { first, _ in first }
        let own: [Int: Control.Kind] = Dictionary(
            uniqueKeysWithValues: operable.compactMap { member in Control.Kind(member, measured: measured.contains(member.id)).map { kind in (member.id, kind) } }
        )
        let lists: [Int: [Int]] = Dictionary(
            uniqueKeysWithValues: operable.filter { member in member.role == .list && own[member.id] == .collection }.map { list in (list.id, list.members(in: held, paging: snapshot.page)) }
        )
        let indexed: [Int: Int] = Dictionary(lists.flatMap { (list: Int, members: [Int]) -> [(Int, Int)] in held[list]?.indices(of: members, in: held) ?? [] }) { first, _ in first }
        let rowKinds: [(Int, Control.Kind)] = lists.values.joined().map { (item: Int) -> (Int, Control.Kind) in (item, held[item]?.position == nil ? own[item] ?? .row : .row) }
        let classes: [Int: Control.Kind] = own.merging(rowKinds) { _, row in row }
        let marked: Set<Int> = Set(operable.filter { member in member.text(.value) != nil && !measured.contains(member.id) }.map(\.id))
        let tabs: [Int: Int] = Dictionary(operable.flatMap { member in (member.role == .tabGroup ? member.tabs(in: held) : []).map { tab in (tab.id, member.id) } }) { first, _ in first }
        let columns: [Int: [Element]] = Dictionary(grouping: operable.filter { member in member.role == .column }) { column in parents[column.id] ?? column.id }
        let headers: [Int: [Int: String]] = columns.mapValues { columns in
            Dictionary(
                columns.compactMap { column -> (Int, String)? in
                    guard let index = column.values[.index]?.integer, let header = column.values[.header]?.element, let label = held[header]?.label else { return nil }
                    return (index, label.text)
                }
            ) { first, _ in first }
        }
        let headed: [Int: String] = Dictionary(
            uniqueKeysWithValues: operable.compactMap { cell -> (Int, String)? in
                guard cell.role == .cell, let index = cell.values[.columnIndexRange]?.range?.location, let table = parents[cell.id].flatMap({ row in parents[row] }) else { return nil }
                return headers[table]?[index].map { header in (cell.id, header) }
            }
        )
        let placements: [(element: Element, parent: Int?, consumer: Int?, column: String?)] = operable.map { member in
            let inner: [Int] = hierarchy.lineage[member.id]?.inner ?? []
            let parent: Int? = zip([member.id] + inner, inner).lazy.compactMap { below, scope in
                classes[scope] == .row ? scope : held[below]?.role == .menu ? hierarchy.walked[below].flatMap { opener in classes[opener] == nil ? nil : opener } : nil
            }.first
            let consumer: Int? =
                inner.first { scope in
                    let role: NSAccessibility.Role? = held[scope]?.role
                    return classes[scope] == .choice && role != .tabGroup || role == .scrollBar || scope == parent && classes[member.id] == nil
                } ?? tabs[member.id]
            return (element: member, parent: parent, consumer: consumer, column: inner.lazy.compactMap { scope in headed[scope] }.first)
        }
        let columned: [Int: String] = Dictionary(uniqueKeysWithValues: placements.compactMap { entry in entry.column.map { column in (entry.element.id, column) } })
        let enclosed: [(element: Element, consumer: Int)] = placements.compactMap { entry in entry.consumer.map { consumer in (entry.element, consumer) } }
        let inside: [Int: [Element]] = Dictionary(grouping: enclosed, by: \.consumer).mapValues { pairs in pairs.map(\.element) }
        let parented: [(element: Element, parent: Int)] = placements.compactMap { entry in entry.parent.map { parent in (entry.element, parent) } }
        let beneath: [Int: [Element]] = Dictionary(grouping: parented, by: \.parent).mapValues { pairs in pairs.map(\.element) }
        let parentOf: [Int: Int] = Dictionary(uniqueKeysWithValues: parented.map { entry in (entry.element.id, entry.parent) })
        let consumed: Set<Int> = Set(enclosed.map(\.element.id))
        let classified: [(element: Element, kind: Control.Kind)] = operable.compactMap { member in consumed.contains(member.id) ? nil : classes[member.id].map { kind in (member, kind) } }
        let taken: Set<Int> = consumed.union(classified.map(\.element.id))
        let candidates: [Element] = classified.filter { entry in entry.element.statesSelection || entry.kind == .action && entry.element.role == .button }.map(\.element)
        let siblingGroups: [[Element]] = Array(Dictionary(grouping: candidates) { element in parents[element.id] ?? element.id }.values)
        let sets: [[Element]] = siblingGroups.flatMap { siblings in
            Dictionary(grouping: siblings, by: \.role).values.filter { set in
                set.count > 1 && (set.first?.statesSelection == true || set.count { member in marked.contains(member.id) } == 1)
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
                    case (.collection, _), (.region, _): [.help]
                    case (.action, .some(.staticText)): [.value, .help]
                    case (.action, _), (.toggle, _), (.choice, _), (.number, _), (.measure, _), (.text, _), (.color, _), (.date, _), (.item, _): [.help, .roleDescription]
                }
            let cell: Control.Label? = element.rowLabel(over: beneath[element.id] ?? [], in: held)
            let named: Control.Label? = kind == .label ? nil : element.label ?? caption ?? fallback.lazy.compactMap(element.labelled).first
            let label: Control.Label? = kind == .row ? cell : named
            return leaders[element.id].map { set in (element, .choice, set, caption) } ?? (element, kind, nil, label)
        }
        let grouped: [Int: [(element: Element, kind: Control.Kind, set: [Element]?, label: Control.Label?)]] = Dictionary(grouping: entries) { entry in owners[entry.element.id] ?? entry.element.id }
        let addressed: [(owner: Int, element: Element, kind: Control.Kind, set: [Element]?, label: Control.Label?, locator: Locator, ref: Int)] = grouped.flatMap {
            (
                owner: Int,
                group: [(element: Element, kind: Control.Kind, set: [Element]?, label: Control.Label?)]
            )
                -> [(owner: Int, element: Element, kind: Control.Kind, set: [Element]?, label: Control.Label?, locator: Locator, ref: Int)] in
            guard let container: Locator = hierarchy.locators[owner] else { return [] }
            let counts: [Locator.Step: Int] = Dictionary(
                group.compactMap { entry in
                    entry.label.flatMap { label in Locator.Step.Key.label(folding: label.text) }.map { key in (Locator.Step(role: .element(entry.element.role ?? .unknown), key: key), 1) }
                },
                uniquingKeysWith: +,
            )
            let named = group.map { element, kind, set, label in
                let key: Locator.Step.Key? = label.flatMap { label in .label(folding: label.text) }
                let shared: Bool = key.map { key in counts[Locator.Step(role: .element(element.role ?? .unknown), key: key), default: 0] > 1 } == true
                return (element: element, kind: kind, set: set, label: shared ? element.labelled(.help) ?? label : label)
            }
            let steps: [Locator.Step] = Locator.Step.distinguish(
                named.map { entry -> (role: NSAccessibility.Role, keys: [Locator.Step.Key]) in
                    guard entry.set != nil else { return entry.element.identify(by: entry.label, withholding: withheld) }
                    let label: Locator.Step.Key? = entry.label.flatMap { label in .label(folding: label.text, withholding: withheld) }
                    return (role: entry.element.role ?? .unknown, keys: [label].compactMap(\.self) + [.members])
                }
            )
            return zip(named, steps).map { entry, step in
                let locator: Locator = container.appending(step)
                return (owner: owner, element: entry.element, kind: entry.kind, set: entry.set, label: entry.label, locator: locator, ref: intern(locator))
            }
        }
        let refs: [Int: Int] = Dictionary(
            hierarchy.scopes.map { scope in (scope.element.id, scope.ref) } + addressed.map { entry in (entry.element.id, entry.ref) }
        ) { first, _ in first }
        let separators: Set<Int> = Set(
            operable.filter { member in
                guard case .menuItem? = member.role, case false? = member.flag(.enabled) else { return false }
                return member.label == nil && member.children.isEmpty
            }.map(\.id)
        )
        let separatorParents: Set<Int> = Set(separators.compactMap { separator in parents[separator] })
        let separated: Set<Int> = Set(
            separatorParents.compactMap { parent in held[parent]?.children }.flatMap { (siblings: [Int]) -> [Int] in
                zip(siblings, siblings.dropFirst()).compactMap { before, after in separators.contains(before) ? after : nil }
            }
        )
        let masks: [(mask: AXMenuItemModifiers, modifier: Modifier)] = [(.shift, .shift), (.option, .option), (.control, .control), (functionModifier, .function)]
        let built: [(owner: Int, control: Control, located: [(ref: Int, element: Int)])] = addressed.map { owner, element, kind, set, label, locator, ref in
            let menus: [Element] = element.children.compactMap { child in held[child] }
            let opened: (ref: Int, element: Int)? = zip(menus, Locator.Step.distinguish(menus.map { menu in menu.identify(by: menu.label, withholding: withheld) }))
                .first { menu, _ in menu.role == .menu }.map { menu, keyed in (ref: intern(locator.appending(keyed)), element: menu.id) }
            let opens: Int? = opened?.ref
            let disclosable: Bool = beneath[element.id]?.contains { cell in cell.role == .disclosureTriangle } == true
            let role: NSAccessibility.Role = element.role ?? .unknown
            let opensMenu: Bool = opens != nil || element.opensPopup || role == .comboBox
            let expandable: Bool = opensMenu || element.values[.linkedUIElements]?.elements.isEmpty == false || kind == .row || role == .disclosureTriangle
            let disclosing: Bool? = kind == .row ? element.flag(.disclosing).flatMap { open in open || disclosable ? open : nil } : nil
            let listed: [Element] =
                switch (set, role) {
                    case (.some(let members), _): members
                    case (.none, .tabGroup): element.tabs(in: held)
                    case (.none, .radioGroup): element.children.compactMap { child in held[child] }
                    case (.none, .popUpButton), (.none, .comboBox): (inside[element.id] ?? []).filter { option in option.children.isEmpty && option.role != .button && option.optionText != nil }
                    case (.none, _): []
                }
            let optionRefs: [Int] = Locator.Step.distinguish(
                listed.map { option in (role: option.role ?? .unknown, keys: [option.optionText.flatMap { text in Locator.Step.Key.label(folding: text, withholding: withheld) }].compactMap(\.self)) }
            ).map { step in intern(locator.appending(step)) }
            let area: Element? = parents[element.id].flatMap { parent in held[parent] }.flatMap { parent in parent.role == .scrollArea ? parent : nil }
            let room: (content: CGSize, shown: CGSize)? = area.flatMap { area in
                guard let content = area.values[.contentSize]?.size, let shown = area.frame?.size else { return nil }
                return (content, shown)
            }
            let bars: [NSAccessibility.Attribute: Double] = Dictionary(
                uniqueKeysWithValues: [(NSAccessibility.Attribute.horizontalScrollBar, \CGSize.width), (.verticalScrollBar, \CGSize.height)].compactMap { attribute, axis in
                    guard room.map({ room in room.content[keyPath: axis] > room.shown[keyPath: axis] }) != false else { return nil }
                    return area?.values[attribute]?.element.flatMap { bar in held[bar]?.values[.value]?.number }.map { position in (attribute, position) }
                }
            )
            let universal: [NSAccessibility.Action] = [.raise, .scrollToVisibleAction]
            let unstated: Set<NSAccessibility.Action> = kind.defaultActions.union(opensMenu ? universal : universal + [.showMenu])
            let actions: [String] = element.actions.filter { action in !unstated.contains(action) }.map { action in element.descriptions[action] ?? action.rawValue }
            let ranges: [AttributeValue] = element.values[.selectedTextRanges]?.list ?? element.values[.selectedTextRange].map { range in [range] } ?? []
            let characters: Int = element.values[.numberOfCharacters]?.integer ?? Int.max
            let textRanges: [Control.TextRange] = ranges.compactMap { value in
                value.range.flatMap { range in
                    range.location >= 0 && range.location != NSNotFound && range.length >= 0 && range.length <= characters - range.location
                        ? Control.TextRange(location: range.location, length: range.length) : nil
                }
            }
            let rowCount: Int? =
                switch lists[element.id] {
                    case .some(let members): members.lazy.compactMap { (member: Int) -> Int? in held[member]?.values[.ariaSetSize]?.integer }.first
                    case .none: element.values[.ariaRowCount]?.integer.flatMap { (count: Int) -> Int? in count >= 0 ? count : nil } ?? element.rows
                }
            let options: [Control.Option] = zip(listed, optionRefs).compactMap { option, ref in option.optionText.map { text in Control.Option(label: text, ref: ref, help: option.text(.help)) } }
            let selection: Element? = listed.first { option in option.statesSelection ? option.values[.value]?.number == 1 || option.flag(.selected) == true : marked.contains(option.id) }
            let chosen: Element? =
                switch (set, role) {
                    case (.none, .tabGroup): element.values[.value]?.element.flatMap { tab in held[tab] } ?? selection
                    case (.some, _), (.none, .radioGroup): selection
                    case (.none, _): nil
                }
            let read: AttributeValue? = element.values[.value].flatMap { value in value.elements.isEmpty ? value : nil }
            let value: AttributeValue? =
                switch (kind, chosen) {
                    case (.choice, .some(let option)): option.optionText.map(AttributeValue.text(value:))
                    case (.text, _) where element.subrole == .secureTextField: nil
                    case (.toggle, _), (.choice, _), (.number, _), (.measure, _), (.color, _), (.date, _), (.text, _), (.label, _): read
                    case (.row, _), (.item, _): element.values[.url]
                    case (.action, _), (.collection, _), (.region, _): nil
                }
            let selected: Control.Evidence? =
                switch (kind, set?.first?.statesSelection) {
                    case (.choice, false): .marked
                    case (.choice, _) where value != nil: .attribute
                    case (.row, _) where element.flag(.selected) == true: .attribute
                    case (_, _): nil
                }
            let mask = AXMenuItemModifiers(rawValue: UInt32(clamping: element.values[.menuItemCmdModifiers]?.integer ?? 0))
            let key: Key? =
                element.values[.menuItemCmdGlyph]?.integer.flatMap(Key.Special.init(glyph:)).map(Key.special)
                ?? element.values[.menuItemCmdVirtualKey]?.integer.flatMap { code in CGKeyCode(exactly: code) }.map(Key.code)
                ?? element.text(.menuItemCmdChar).flatMap(\.first).map(Key.character)
            let modifiers: [Modifier] = (mask.contains(.noCommand) ? [] : [.command]) + masks.filter { pair in mask.contains(pair.mask) }.map(\.modifier)
            let frames: [CGRect] = (set ?? [element]).compactMap { shown in
                let ancestors: [Int] = Array(Swift.sequence(first: shown.id) { id in parents[id] }.dropFirst().prefix(held.count))
                let areas: [CGRect] = ancestors.compactMap { id in held[id] }.filter { scope in scope.role == .scrollArea }.compactMap(\.frame)
                let visible: CGRect? = shown.frame.map { frame in areas.reduce(frame) { cut, area in cut.intersection(area) } }
                return visible.flatMap { frame in frame.isEmpty ? nil : frame }
            }
            let inputs: [String] = (element.values[.userInputLabels]?.list?.compactMap(\.text) ?? []).filter { text in !text.isEmpty && text != label?.text }
            let primary: Int? = element.values[.menuItemPrimaryUIElement]?.element.flatMap { item in item == element.id ? nil : refs[item] }
            let control = Control(
                ref: ref,
                locator: locator,
                kind: kind,
                role: role,
                subrole: element.subrole,
                group: role == .group ? true : nil,
                label: label,
                labels: inputs.isEmpty ? nil : inputs,
                section: Swift.sequence(first: element.id) { child in parents[child] }.prefix(held.count).prefix { scope in scope != parentOf[element.id] }.lazy.compactMap { scope in
                    sections[scope]
                }.first,
                value: value,
                enabled: element.flag(.enabled),
                focused: element.flag(.focused) == true || snapshot.focused == element.id ? true : nil,
                selected: selected,
                help: set == nil ? element.text(.help) : nil,
                frame: frames.first.map { first in frames.dropFirst().reduce(first) { union, frame in union.union(frame) } },
                positional: locator.positional,
                options: options.isEmpty ? nil : options,
                range: Control.Range(element),
                mark: kind == .item ? element.text(.menuItemMarkChar) : nil,
                shortcut: kind == .item ? key.map { key in Control.Shortcut(key: key, modifiers: modifiers) } : nil,
                opens: opens,
                opensPopup: element.opensPopup ? true : nil,
                popup: element.text(NSAccessibility.Attribute(rawValue: kAXPopupValueAttribute)).flatMap(Control.Popup.init(rawValue:)),
                separated: separated.contains(element.id) ? true : nil,
                alternate: primary,
                placeholder: element.text(.placeholderValue),
                level: kind == .row ? element.values[.disclosureLevel]?.integer : nil,
                index: kind == .row ? element.values[.index]?.integer ?? indexed[element.id] : nil,
                parent: parentOf[element.id].flatMap { parent in refs[parent] },
                expanded: expandable ? element.flag(.expanded) ?? disclosing : nil,
                actions: actions.isEmpty ? nil : actions,
                alternateUIVisible: element.actions.contains(.showAlternateUI) ? element.flag(.alternateUIVisible) : nil,
                disclosedBy: element.values[.disclosedByRow]?.element.flatMap { row in refs[row] },
                total: kind == .collection ? rowCount : nil,
                sort: Control.Sort(element.text(.sortDirection).map(NSAccessibility.SortDirectionValue.init(rawValue:))),
                column: columned[element.id],
                scroll: area.map { area in Control.Scroll(contentSize: area.values[.contentSize]?.size, horizontalScrollBar: bars[.horizontalScrollBar], verticalScrollBar: bars[.verticalScrollBar]) },
                selectedTextRanges: textRanges.isEmpty ? nil : textRanges,
                numberOfCharacters: kind == .text ? element.values[.numberOfCharacters]?.integer : nil,
                insertionPointLineNumber: element.values[.insertionPointLineNumber]?.integer.flatMap { line in line == NSNotFound ? nil : line },
                runs: snapshot.runs[element.id]?.map { run in run.referring(to: refs, in: held) },
                invalid: element.text(.invalid).flatMap(Control.Invalid.init(rawValue:)),
                required: element.flag(.required),
                current: element.text(.ariaCurrent).flatMap(Control.Current.init(rawValue:)),
            )
            return (
                owner: owner,
                control: control,
                located: [(ref: ref, element: element.id)] + zip(optionRefs, listed.map(\.id)).map { ref, member in (ref: ref, element: member) } + [opened].compactMap(\.self),
            )
        }
        let byOwner: [Int: [Control]] = Dictionary(grouping: built, by: \.owner).mapValues { entries in entries.map(\.control) }
        return (refs, titles, taken, byOwner, built.flatMap(\.located))
    }

    private static func buildContainers(
        snapshot: AccessibilitySnapshot,
        held: [Int: Element],
        hierarchy: Hierarchy,
        refs: [Int: Int],
        titles: Set<Int>,
        taken: Set<Int>,
        heads: Set<Int>,
        controls: [Int: [Control]],
    ) -> [Container] {
        let truncated: Set<Int> = Set(snapshot.truncated)
        let windowRows: [CGWindowID: InstanceState.Window] = Dictionary(snapshot.windows.map { row in (row.number, row) }) { first, _ in first }
        let popUpLevel: CGWindowLevel = CGWindowLevelForKey(.popUpMenuWindow)
        return hierarchy.scopes.map { element, kind, locator, ref in
            let inner: [Element] = hierarchy.members[element.id] ?? []
            let frame: CGRect? = element.frame.flatMap { frame in frame.isEmpty ? nil : frame }
            let closed: Bool = kind == .menu && frame == nil
            let chain: [Int] = Array(Swift.sequence(first: element.id) { scope in hierarchy.owners[scope] }.prefix(held.count))
            let owned: CGWindowID? = chain.lazy.compactMap { scope in held[scope]?.window }.first
            let menuRows: [InstanceState.Window] =
                frame.map { frame in snapshot.windows.filter { row in row.onScreen && row.layer >= popUpLevel && row.frame.contains(frame) } } ?? []
            let enclosing: InstanceState.Window? = menuRows.min { first, second in first.frame.width * first.frame.height < second.frame.width * second.frame.height }
            let window: CGWindowID? = kind == .menu ? enclosing?.number ?? owned : owned ?? enclosing?.number
            let row: InstanceState.Window? = window.flatMap { number in windowRows[number] }
            let title: String? = element.label?.text
            let modal: Bool = element.flag(.modal) == true
            let shownText: [String] = inner.filter { member in member.role == .staticText && member.worded && !titles.contains(member.id) && !taken.contains(member.id) }
                .compactMap { member in member.text(.value) }.filter { line in line != title }
            let cut: Bool = truncated.contains(element.id) || inner.contains { member in truncated.contains(member.id) }
            let edited: Bool? = element.values[.closeButton]?.element.flatMap { button in held[button]?.flag(.edited) }
            let buttons: [Int] = [NSAccessibility.Attribute.closeButton, .minimizeButton, .zoomButton, .fullScreenButton].compactMap { attribute in
                element.values[attribute]?.element.flatMap { button in refs[button] }
            }
            return Container(
                ref: ref,
                locator: locator,
                kind: kind,
                title: title,
                help: element.text(.help),
                document: element.text(.document).flatMap(URL.init(string:)),
                edited: edited,
                fullScreen: element.flag(.fullScreen),
                minimized: element.flag(.minimized),
                loaded: element.flag(.loaded),
                loadingProgress: element.values[.loadingProgress]?.number,
                window: window,
                frame: frame,
                layer: row?.layer,
                closed: closed,
                modal: modal,
                prompting: modal || kind.isPrompting || row?.remote != nil,
                focused: element.flag(.focused) ?? element.flag(.main),
                parent: hierarchy.owners[element.id].flatMap { owner in refs[owner] },
                default: element.values[.defaultButton]?.element.flatMap { button in refs[button] },
                cancel: element.values[.cancelButton]?.element.flatMap { button in refs[button] },
                close: element.values[.closeButton]?.element.flatMap { button in refs[button] },
                windowButtons: buttons.isEmpty ? nil : buttons,
                text: shownText,
                runs: snapshot.runs[element.id]?.map { run in run.referring(to: refs, in: held) },
                truncated: cut,
                opaque: heads.contains(element.id),
                controls: controls[element.id] ?? [],
            )
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Element {
    // --- [STATES]

    fileprivate var statesSelection: Bool {
        let subroles: [NSAccessibility.Subrole] = [.segment, .tabButtonSubrole]
        return role == .radioButton || subrole.map(subroles.contains) == true
    }

    fileprivate var worded: Bool { text(.value)?.unicodeScalars.contains { scalar in !scalar.properties.isWhitespace && scalar.properties.generalCategory != .privateUse } == true }

    func flag(_ attribute: NSAccessibility.Attribute) -> Bool? { values[attribute]?.bool ?? values[attribute]?.integer.map { value in value != 0 } }

    // --- [HIERARCHY]

    private var orderedChildren: [Int] {
        let stated: [Int] = values[.children]?.elements ?? []
        guard let navigation = values[.childrenInNavigationOrderAttribute]?.elements, !navigation.isEmpty else { return stated }
        return Array(OrderedSet(navigation).intersection(stated).union(stated))
    }

    var children: [Int] {
        switch role {
            case .some(.table), .some(.outline): values[.visibleRows].map { rows in rows.elements + columns } ?? orderedChildren
            case .some(.list): values[.visibleChildren]?.elements ?? orderedChildren
            case .some(.column): []
            case .some, .none: orderedChildren
        }
    }

    fileprivate var columns: [Int] { (values[.header]?.elements ?? []) + (values[.visibleColumns]?.elements ?? []) }

    func children(paging page: AccessibilitySnapshot.Page?) -> [Int] { page.flatMap { page in page.collection == id ? page.rows + columns : nil } ?? children }

    fileprivate var position: Int? { values[.ariaPosInSet]?.integer.map { place in place - 1 } }

    func members(in held: [Int: Element], paging page: AccessibilitySnapshot.Page?) -> [Int] {
        children(paging: page).flatMap { (child: Int) -> [Int] in
            let set: [Int] = held[child].map { (member: Self) -> [Int] in member.position == nil ? member.positioned(in: held) : [] } ?? []
            return set.isEmpty ? [child] : set
        }
    }

    func members(in held: [Int: Element], paging page: AccessibilitySnapshot.Page?, within window: Range<Int>) -> [Int] {
        indices(of: members(in: held, paging: page), in: held).compactMap { (member: Int, index: Int) -> Int? in window.contains(index) ? member : nil }
    }

    fileprivate func indices(of members: [Int], in held: [Int: Element]) -> [(Int, Int)] {
        members.compactMap { (member: Int) -> (Int, Int)? in held[member].flatMap(index(of:)).map { (index: Int) -> (Int, Int) in (member, index) } }
    }

    private func index(of member: Element) -> Int? { member.position ?? values[.children]?.elements.firstIndex(of: member.id) }

    private func positioned(in held: [Int: Element]) -> [Int] {
        var found: [Int] = []
        var seen: Set<Int> = [id]
        var pending: [Int] = children.reversed()
        while let next = pending.popLast() {
            guard seen.insert(next).inserted, let element = held[next] else { continue }
            switch (element.position, Control.Kind(element, measured: false)) {
                case (.some, _): found.append(next)
                case (.none, .some): continue
                case (.none, .none): pending += element.children.reversed()
            }
        }
        return found
    }

    fileprivate func tabs(in held: [Int: Element]) -> [Element] {
        let stated: [Element] = (values[.tabs]?.elements ?? []).compactMap { tab in held[tab] }
        let selecting: [Element] = children.compactMap { child in held[child] }.filter(\.statesSelection)
        return stated.isEmpty ? selecting : stated
    }

    // --- [LABELS]

    fileprivate var label: Control.Label? {
        let stated: Control.Label? = labelled(.title) ?? labelled(.description) ?? labelled(.attributedDescription)
        let read: Control.Label? = stated ?? recognized.map { line in Control.Label(text: line.text, source: .recognized) }
        return read ?? labelled(.userInputLabels) ?? labelled(.filename)
    }

    fileprivate var optionText: String? { label?.text ?? text(.value) }

    func rowLabel(over cells: [Self], in held: [Int: Self]) -> Control.Label? {
        ([self] + cells).lazy.compactMap { shown in shown.label ?? shown.caption(in: held) ?? shown.labelled(.value) }.first
    }

    fileprivate func labelled(_ attribute: NSAccessibility.Attribute) -> Control.Label? {
        let stated: [AttributeValue] = values[attribute].map { value in value.list ?? [value] } ?? []
        let source: Control.Label.Source? =
            switch attribute {
                case .value: .value
                case .roleDescription: .roleDescription
                default: nil
            }
        return stated.lazy.compactMap(\.text).first { text in !text.isEmpty }.map { text in Control.Label(text: text, source: source) }
    }

    fileprivate func caption(in held: [Int: Element]) -> Control.Label? {
        let titled: Element? = values[.titleUIElement]?.element.flatMap { title in held[title] }
        return (titled?.text(.value) ?? titled?.text(.title)).map { text in Control.Label(text: text, source: nil) }
    }

    // --- [LOCATORS]

    fileprivate func identify(by label: Control.Label?, withholding withheld: (String) -> URL?) -> (role: NSAccessibility.Role, keys: [Locator.Step.Key]) {
        let document: Locator.Step.Key? = text(.document).flatMap(URL.init(string:)).map(Locator.Step.Key.document(at:))
        let keys: [Locator.Step.Key?] = [
            (text(.identifier) ?? text(.domIdentifier)).map { identifier in withheld(identifier).map(Locator.Step.Key.document(at:)) ?? .identifier(value: identifier) },
            document,
            document == nil ? label.flatMap { label in .label(folding: label.text, withholding: withheld) } : nil,
        ]
        return (role: role ?? .unknown, keys: keys.compactMap(\.self) + [.sole])
    }
}
