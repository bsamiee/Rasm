internal import CoreGraphics
internal import Encoding
internal import Foundation
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

package struct InterfaceTree: Encodable, Sendable {
    // --- [TYPES]

    @TaggedDecodable
    package enum ReadScope: Sendable {
        case application
        case container(ref: Int)
        case menu(ref: Int)
        case rows(ref: Int, from: Int, count: Int)
        case text(ref: Int)
        case menus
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

    private enum PointerKeys: CodingKey {
        case cursor, draggingFrame
    }

    // --- [PROPERTIES]

    let sequence: Int
    let containers: [Container]
    let located: [Int: Int]
    let drawn: [Int: (window: CGWindowID, frame: CGRect)]
    let cursor: DesktopCursor.Shape?
    let draggingFrame: CGRect?

    // --- [INITIALIZATION]

    init(
        sequence: Int,
        containers: [Container],
        located: [Int: Int],
        drawn: [Int: (window: CGWindowID, frame: CGRect)] = [:],
        cursor: DesktopCursor.Shape? = nil,
        draggingFrame: CGRect? = nil,
    ) {
        self.sequence = sequence
        self.containers = containers
        self.located = located
        self.drawn = drawn
        self.cursor = cursor
        self.draggingFrame = draggingFrame
    }

    init(
        _ snapshot: AccessibilitySnapshot,
        sequence: Int,
        under: [Int: Locator] = [:],
        locale: Locale = .autoupdatingCurrent,
        cursor: DesktopCursor.Shape? = nil,
        draggingFrame: CGRect? = nil,
        ref intern: (Locator) -> Int,
    ) {
        let read: [Int: AccessibilityElement] = Dictionary(snapshot.elements.map { element in (element.id, element) }) { first, _ in first }
        let (regions, held, roots, recognizedLabels) = InterfaceHierarchy.synthesizeDrawnElements(snapshot: snapshot, read: read)
        let withheld: (String) -> URL? = InterfaceHierarchy.buildRedactionMatcher(snapshot: snapshot, held: held)
        let hierarchy = InterfaceHierarchy.walk(
            roots: roots,
            held: held,
            snapshot: snapshot,
            recognizedLabels: recognizedLabels,
            under: under,
            withheld: withheld,
            intern: intern,
        )
        let built = ControlBuilder(
            snapshot: snapshot,
            held: held,
            hierarchy: hierarchy,
            recognizedLabels: recognizedLabels,
            locale: locale,
        ).build(withheld: withheld, intern: intern)
        let heads: Set<Int> = Set(regions.map(\.head.id))
        let assembled: [Container] = InterfaceHierarchy.buildContainers(
            snapshot: snapshot,
            held: held,
            hierarchy: hierarchy,
            recognizedLabels: recognizedLabels,
            heads: heads,
            controls: built,
        )
        let shownElements: [AccessibilityElement] = regions.flatMap { region in region.hosted ? region.members : [region.head] + region.members }
        let shown: Set<Int> = Set(shownElements.map(\.id))
        let locatedPairs: [(ref: Int, element: Int)] = hierarchy.scopes.map { scope in (ref: scope.ref, element: scope.element.id) } + built.located
        self.sequence = sequence
        containers = assembled
        located = Dictionary(locatedPairs.compactMap { entry in shown.contains(entry.element) ? nil : (entry.ref, entry.element) }) { first, _ in first }
        drawn = Dictionary(
            locatedPairs.compactMap { entry -> (Int, (window: CGWindowID, frame: CGRect))? in
                guard shown.contains(entry.element), let element = held[entry.element], let window = element.window, let frame = element.frame else { return nil }
                return (entry.ref, (window, frame))
            }
        ) { first, _ in first }
        self.cursor = cursor
        self.draggingFrame = draggingFrame
    }

    // --- [OPERATIONS]

    package func encode(to encoder: any Encoder) throws {
        let refs = Set(containers.map(\.ref))
        let isNestedContainer: (Container) -> Bool = { each in each.parent.map { parent in parent != each.ref && refs.contains(parent) } == true }
        let inside = containers.filter(isNestedContainer)
        let roots = containers.filter { each in !isNestedContainer(each) }
        let nested: [Int: [Container]] = Dictionary(grouping: inside) { container in container.parent ?? container.ref }

        func control(_ held: Control, cells: [Int: [Control]], rows: [Control] = []) -> Node {
            let options: [Node] = (held.options ?? []).map(Node.option)
            let cellNodes: [Node] = (cells[held.ref] ?? []).map { cell in control(cell, cells: cells) }
            let rowNodes: [Node] = rows.map { row in control(row, cells: cells) }
            return .control(held, children: options + cellNodes + rowNodes)
        }

        func container(_ held: Container) -> Node {
            let listed = Set(held.controls.map(\.ref))
            let isInnerControl: (Control) -> Bool = { each in each.parent.map { parent in parent != each.ref && listed.contains(parent) } == true }
            let inner = held.controls.filter(isInnerControl)
            let top = held.controls.filter { each in !isInnerControl(each) }
            let cells: [Int: [Control]] = Dictionary(grouping: inner) { cell in cell.parent ?? cell.ref }
            let runs = Array(
                Swift.sequence(state: top[...]) { slice -> (held: Control, rows: [Control])? in
                    guard let head = slice.popFirst() else { return nil }
                    guard head.kind == .collection else { return (head, []) }
                    let rowCount = slice.prefix { item in item.kind == .row }.count
                    let rows = Array(slice.prefix(rowCount))
                    slice = slice.dropFirst(rowCount)
                    return (head, rows)
                }
            )
            let controlNodes: [Node] = runs.map { run in control(run.held, cells: cells, rows: run.rows) }
            let childContainers: [Node] = (nested[held.ref] ?? []).map(container)
            return .container(held, children: controlNodes + childContainers)
        }

        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(sequence, forKey: .sequence)
        try fields.encode(roots.map(container), forKey: .elements)
        if cursor != nil || draggingFrame != nil {
            var pointer = fields.nestedContainer(keyedBy: PointerKeys.self, forKey: .pointer)
            try pointer.encodeIfPresent(draggingFrame, forKey: .draggingFrame)
            try pointer.encodeIfPresent(cursor, forKey: .cursor)
        }
    }
}
