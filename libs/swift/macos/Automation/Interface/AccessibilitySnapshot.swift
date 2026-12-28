internal import AccessibilityControl
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

struct AccessibilitySnapshot: Sendable {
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

    private static let transientRoles: Set<NSAccessibility.Role> = [.sheet, .popover, .drawer, .menu]
    private static let levels = (popUps: Set([CGWindowLevelForKey(.modalPanelWindow), CGWindowLevelForKey(.popUpMenuWindow)]), menuBar: CGWindowLevelForKey(.mainMenuWindow))

    var elements: [ElementSnapshot<ElementID>]
    var roots: [ElementID]
    let windows: [InstanceState.Window]
    let documents: [URL]
    let regular: Bool
    let focused: ElementID?
    var truncated: [ElementID]
    let bars: OrderedDictionary<ElementID, NSAccessibility.Attribute>
    var listedWindows: (ids: Set<ElementID>, asked: ContinuousClock.Instant)?
    var full: Set<ElementID> = []
    var headers: Set<ElementID> = []
    var prioritized = false
    var recognized: [CGWindowID: [RecognizedText]] = [:]
    var runs: [ElementID: [Control.Run<ElementID>]] = [:]
    var page: Page?
    var anchors: [ElementID: Anchor] = [:]

    var incomplete: Set<ElementID> {
        let partial = elements.lazy.filter { element in
            !element.referenceFailures.isEmpty || element.observations.contains(where: \.unresolved) || element.failures.contains { !$0.isAbsent || $0 == .missing || $0 == .null }
        }
        return Set(truncated).union(headers).union(page.map { [$0.collection] } ?? []).union(partial.map(\.id))
    }

    consuming func with(_ edit: (inout Self) -> Void) -> Self {
        edit(&self)
        return self
    }

    func window(of element: ElementSnapshot<ElementID>, within tolerance: CGFloat) -> CGWindowID? {
        let number = element.window
        let role = element.role
        switch (role, element.frame) {
        case (.window, _) where number != nil: return number
        case (let role?, let frame?) where frame.isFiniteNonEmpty && (role == .window || Self.transientRoles.contains(role)):
            let matches = windows.lazy.filter { row in
                let bounds = row.frame
                let distance = max(abs(bounds.minX - frame.minX), abs(bounds.minY - frame.minY), abs(bounds.width - frame.width), abs(bounds.height - frame.height))
                return row.onScreen && bounds.isFiniteNonEmpty && distance <= tolerance
            }.prefix(2)
            return switch matches.count {
            case 1: matches.first?.number ?? number
            default: number
            }
        default: return number
        }
    }

    func coverage(within tolerance: CGFloat) -> (described: Set<CGWindowID>, hosts: [CGWindowID: ElementID], drawn: [(window: InstanceState.Window, popUp: Bool)]) {
        let read = Set(elements.map(\.id))
        let partial = incomplete
        let surfaces = elements.compactMap { element in window(of: element, within: tolerance).map { (number: $0, element: element) } }
        let covered = Set(surfaces.filter { _, element in partial.contains(element.id) || element.hidesValue || element.children(paging: page).contains(where: read.contains) }.map(\.number))
        let candidates = surfaces.filter { number, element in !covered.contains(number) && (element.role == .window || element.role.map(Self.transientRoles.contains) == true) }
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

extension ElementSnapshot<ElementID> {
    fileprivate var failures: [AccessibilityError] {
        let details = [metadata.actions?[case: \.failure], metadata.window?[case: \.failure], metadata.rowCount?[case: \.failure]]
        let descriptions = metadata.descriptions?.values.compactMap { $0[case: \.failure] } ?? []
        let write = metadata.writability.values.compactMap { $0[case: \.failure] }
        let counts = metadata.counts.values.compactMap { $0[case: \.failure] }
        let fields = observations.compactMap(\.error) + observations.compactMap(\.countError)
        return [details.compactMap(\.self), descriptions, write, counts, fields].joined().map(\.cause)
    }

    var invalidated: Bool { failures.contains { $0 == .notOpen || $0 == .noSuchProcess } || observations.contains { $0.observation == .refused(.invalidUIElement) } }

    func hasCompleteReferences(in attribute: NSAccessibility.Attribute) -> Bool {
        observations.firstIndex { $0.name == attribute }.map { index in referenceFailures[index] == nil && observations[index].hasCompleteReferences } ?? false
    }
}

extension ElementSnapshot.Field where Reference == ElementID {
    fileprivate var hasCompleteReferences: Bool {
        switch (observation, offset) {
        case (.refused(.noValue), 0), (.refused(.attributeUnsupported), 0): (count ?? 0) == 0 && error?.isAbsent != false && countError?.isAbsent != false
        case _ where error != nil || countError != nil: false
        case (.value(.list(let slots)), 0): (count ?? slots.count) == slots.count && Set(slots.lazy.compactMap(\.element)).count == slots.count
        case (.value(.element), 0): name == .header && (count ?? 1) == 1
        default: false
        }
    }

    fileprivate var unresolved: Bool {
        switch observation {
        case .refused(let status): !status.isAbsent || (count ?? 0) > offset
        case .missing, .unanswered, .malformed, .value(.malformed), .value(.refused), .value(.unresolved), .value(.truncated), .value(.null): true
        case .null: (count ?? 0) > offset || [NSAccessibility.Attribute.role, .subrole, .containsProtectedContent, .parent, .children, .value, .enabled, .position, .size].contains(name)
        case .value(let value):
            switch name {
            case .role, .subrole: value.text?.isEmpty != false
            case .containsProtectedContent, .enabled: value.flag == nil
            case .parent: value.element == nil
            case .position: value.point?.isFinite != true
            case .size: value.size.map { $0.isFinite && $0.width >= 0 && $0.height >= 0 } != true
            case .children, .rows, .columns, .visibleRows, .visibleColumns, .visibleChildren, .tabs, .windows: !hasCompleteReferences
            default: false
            }
        }
    }
}
