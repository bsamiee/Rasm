internal import AccessibilityControl
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
internal import Containers
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

struct AccessibilitySnapshot: Editable, Sendable {
    struct Page: Sendable {
        let collection: ElementID
        let rows: [ElementID]
        var offset: Int? = nil
    }

    struct Anchor: Sendable {
        let locator: Locator
        let parent: Int?
        let window: CGWindowID?
        let title: String?
    }

    private static let levels = (popUps: Set([CGWindowLevelForKey(.modalPanelWindow), CGWindowLevelForKey(.popUpMenuWindow)]), menuBar: CGWindowLevelForKey(.mainMenuWindow))

    let asked: ContinuousClock.Instant
    let sequence: Int
    var elements: [ElementSnapshot<ElementID>]
    var roots: [ElementID]
    let windows: [InstanceState.Window]
    let documents: [URL]
    let regular: Bool
    let focused: ElementID?
    var truncated: [ElementID]
    let bars: OrderedDictionary<ElementID, NSAccessibility.Attribute>
    var applicationRead: ContinuousClock.Instant?
    var readAt: [ElementID: ContinuousClock.Instant] = [:]
    var hosted: [ElementID: [ElementID]] = [:]
    var listedWindows: (ids: Set<ElementID>, asked: ContinuousClock.Instant)?
    var full: Set<ElementID> = []
    var unexpanded: Set<ElementID> = []
    var isPrioritized = false
    var recognized: [CGWindowID: [RecognizedText]] = [:]
    var runs: [ElementID: [TextRun<ElementID>]] = [:]
    var page: Page?
    var anchors: [ElementID: Anchor] = [:]

    var incomplete: Set<ElementID> {
        let partial = elements.lazy.filter { element in
            !element.unpositionedReferenceFailures.isEmpty || element.observations.contains(where: \.unresolved) || element.failures.contains { !$0.isAbsent || $0 == .missing || $0 == .null }
        }
        return Set(truncated).union(unexpanded).union(page.map { [$0.collection] } ?? []).union(partial.map(\.id))
    }

    func window(of element: ElementSnapshot<ElementID>, within tolerance: CGFloat) -> CGWindowID? {
        let number = element.window
        switch (element.role, element.frame?.finiteNonEmpty) {
        case (.window, _) where number != nil: return number
        case (let role?, let frame?) where role == .window || role.drawsTransientWindow:
            let matches = windows.lazy.filter { row in
                let bounds = row.frame
                let distance = max(abs(bounds.minX - frame.minX), abs(bounds.minY - frame.minY), abs(bounds.width - frame.width), abs(bounds.height - frame.height))
                return row.onScreen && bounds.isFiniteNonEmpty && distance <= tolerance
            }.prefix(2)
            return matches.count == 1 ? matches.first?.number : number
        case (_, _): return number
        }
    }

    func coverage(within tolerance: CGFloat) -> (described: Set<CGWindowID>, hosts: [CGWindowID: ElementID], drawn: [(window: InstanceState.Window, popUp: Bool)]) {
        let read = Set(elements.map(\.id))
        let partial = incomplete
        let surfaces = elements.compactMap { element in window(of: element, within: tolerance).map { (number: $0, element: element) } }
        let covered = Set(
            surfaces.filter { _, element in partial.contains(element.id) || !element.canDisclose || hosted[element.id] != nil || element.children(paging: page).contains(where: read.contains) }.map(
                \.number))
        let candidates = surfaces.filter { number, element in !covered.contains(number) && (element.role == .window || element.role?.drawsTransientWindow == true) }
        let owners: [CGWindowID: ElementID?] = Dictionary(candidates.map { ($0.number, Optional($0.element.id)) }) { first, next in first == next ? first : nil }
        let hosts = owners.compactMapValues(\.self)
        let described = covered.union(owners.keys.filter { hosts[$0] == nil })
        let drawn: [(window: InstanceState.Window, popUp: Bool)] = windows.filter { row in
            row.onScreen && row.frame.isFiniteNonEmpty && !described.contains(row.number) && (row.container == nil || hosts[row.number] != nil)
        }.map { row in (window: row, popUp: Self.levels.popUps.contains(row.layer)) }.filter { drawn in drawn.popUp || drawn.window.layer < Self.levels.menuBar }
        return (described, hosts, drawn)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSAccessibility.Role { fileprivate var drawsTransientWindow: Bool { self == .menu || isTransientSurface } }

extension ElementSnapshot<ElementID> {
    var invalidated: Bool { failures.contains { $0 == .notOpen || $0 == .noSuchProcess } || observations.contains { $0.observation == .refused(.invalidUIElement) } }

    fileprivate var failures: [AccessibilityError] { metadata.failures + observations.compactMap(\.error) + observations.compactMap(\.countError) }

    func hasCompleteReferences(in attribute: NSAccessibility.Attribute) -> Bool {
        observations.firstIndex { $0.name == attribute }.map { index in unpositionedReferenceFailures[index] == nil && observations[index].hasCompleteReferences } ?? false
    }
}

extension ElementSnapshot.Field where Reference == ElementID {
    private static let validators: [NSAccessibility.Attribute: @Sendable (AttributeValue<ElementID>) -> Bool] = [
        .role: { $0.text?.isEmpty == false }, .subrole: { $0.text?.isEmpty == false }, .containsProtectedContent: { $0.flag != nil }, .enabled: { $0.flag != nil }, .parent: { $0.element != nil },
        .position: { $0.point?.isFinite == true }, .size: { $0.size.map { size in size.isFinite && size.width >= 0 && size.height >= 0 } == true }
    ]
    private static let collections: Set<NSAccessibility.Attribute> = [
        .children, .childrenInNavigationOrderAttribute, .rows, .columns, .visibleRows, .visibleColumns, .visibleChildren, .tabs, .windows, .linkedUIElements
    ]
    private static let required = Set(validators.keys).union([.children, .value])

    fileprivate var hasCompleteReferences: Bool {
        switch (observation, offset) {
        case _ where truncated || !referenceErrors.isEmpty: false
        case (.refused(.noValue), 0), (.refused(.attributeUnsupported), 0): (count ?? 0) == 0 && error?.isAbsent != false && countError?.isAbsent != false
        case _ where error != nil || countError != nil: false
        case (.value(.list(let slots)), 0): (count ?? slots.count) == slots.count && Set(slots.lazy.compactMap(\.element)).count == slots.count
        case (.value(.element), 0): name == .header && (count ?? 1) == 1
        case (_, _): false
        }
    }

    fileprivate var unresolved: Bool {
        switch observation {
        case _ where truncated || !referenceErrors.isEmpty: true
        case .refused(let status): !status.isAbsent || (count ?? 0) > offset
        case .missing, .unanswered, .malformed, .value(.malformed), .value(.refused), .value(.unresolved), .value(.truncated), .value(.null): true
        case .null: (count ?? 0) > offset || Self.required.contains(name)
        case .value(let value): Self.collections.contains(name) ? !hasCompleteReferences : Self.validators[name].map { isValid in !isValid(value) } == true
        }
    }
}
