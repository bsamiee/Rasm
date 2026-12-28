internal import AccessibilityControl
internal import AppKit
internal import Concurrency
internal import Interface

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated struct HierarchyCapture: Sendable {
    struct Page: Sendable {
        let rows: [Inspection.Row.Step]
        let next: Int
        let reported: Int?
        let lastReported: Int?
        let hasMore: Bool
        let error: AccessibilityError?
        let countError: AccessibilityError?

        var unresolved: Int { next - rows.count }
        var isIncomplete: Bool { unresolved > 0 || error != nil || countError != nil || reported.map { $0 < next } == true }

        func nextRange(limit: Int) -> Range<Int>? {
            let capacity = min(limit, (reported ?? .max) - next)
            switch capacity {
            case let capacity where hasMore && capacity > 0: next..<(next + capacity)
            default: nil
            }
        }
    }

    struct Reading: Sendable {
        let capture: HierarchyCapture
        let previews: [Element: Result<ElementSnapshot<Element>, AccessibilityError>]
    }

    static let attributes = preview.attributes + [.roleDescription, .value, .help, .enabled, .focused, .selected, .position, .size]
    static let pageSize = 24
    static let rowLimit = 600

    private static let preview = ElementSnapshotRequest(attributes: [.role, .title, .description, .identifier], excludingProtectedContent: true)

    let graph: Hierarchy<Element>
    let sample: Result<ElementSnapshot<Element>, AccessibilityError>
    let page: Page?

    private var childrenEdge: Hierarchy<Element>.Edge? { graph.rootNode?.edges.first { $0.attribute == .children } }
    private var childrenField: ElementSnapshot<Element>.Field? { graph.rootNode?.fields.first { $0.name == .children } }
    private var issue: AccessibilityError? { graph.rootNode?.error ?? graph.limits.first { $0 == .unavailable || $0 == .deadline }.map(AccessibilityError.incomplete) }

    var childCount: Int? {
        switch page {
        case let page?: page.reported
        case nil: childrenEdge?.count
        }
    }
    fileprivate var isBranch: Bool {
        max(childCount ?? 0, page?.rows.count ?? childrenEdge?.references.count ?? 0) > 0 || page?.hasMore == true
            || page == nil && childrenField?.countError?.isAbsent == false
    }
    var isIncomplete: Bool { issue != nil || page?.isIncomplete == true }

    @concurrent static func read(
        _ element: Element, client: AccessibilityClient, reusing cached: Self?, children: Range<Int>?, excluding destroyed: Set<Element>, timeout: Duration
    ) async throws(AccessibilityError) -> Reading {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let offset = children?.lowerBound ?? 0
        let limit = children?.count ?? 0
        let fields: [NSAccessibility.Attribute] =
            switch cached {
            case nil: attributes
            case .some: []
            }
        let graph = try await element.hierarchy(
            .init(
                attributes: fields, maxDepth: 0, maxNodes: 1, maxArrayCount: max(pageSize, limit), maxBoundaryReferences: limit, arrayOffsets: [.children: offset], timeout: remaining(until: deadline),
                excludingProtectedContent: true))
        let current = Self(graph: graph, sample: graph.rootReading, page: nil)
        switch current.sample {
        case .success(let snapshot) where snapshot.canDisclose && children != nil && (cached != nil || current.isBranch): break
        default: return Reading(capture: current, previews: [element: current.sample])
        }
        let edge = current.childrenEdge
        let field = current.childrenField
        let reported = edge?.count
        let start = edge?.offset ?? offset
        let slots = edge?.references ?? []
        let next = start + slots.count
        let error: AccessibilityError? =
            switch (field?.error ?? current.issue, slots.isEmpty) {
            case (nil, true) where limit > 0 && reported.map({ start < $0 }) == true: .missing
            case (let error, _): error
            }
        switch (cached, slots.isEmpty, error) {
        case (.some, true, let error?) where limit > 0: throw error
        default: break
        }
        let rows = slots.enumerated().compactMap { index, child in child.map { Inspection.Row.Step(element: $0, relationship: .children, slot: start + index) } }
        let retained = cached?.page?.rows.prefix { $0.slot < start } ?? []
        let page = Page(
            rows: Array(retained) + rows, next: next, reported: reported, lastReported: reported ?? cached?.page?.lastReported ?? cached?.childCount,
            hasMore: field?.nextOffset(after: slots.count, requesting: limit) != nil, error: error, countError: field?.countError)
        let original = cached ?? current
        let capture = Self(graph: original.graph, sample: original.sample, page: page)
        try AccessibilityError.checkCancellation()
        let requests = rows.filter { !destroyed.contains($0.element) }.map { ($0.element, preview) }
        let previews: [Result<ElementSnapshot<Element>, AccessibilityError>] =
            switch ContinuousClock.now.duration(to: deadline) {
            case let remaining where remaining > .zero: await client.snapshots(requests, timeout: remaining)
            default: requests.map { _ in .failure(.unanswered) }
            }
        try AccessibilityError.checkCancellation()
        let latest = Dictionary(zip(requests.lazy.map(\.0), previews)) { first, next in
            switch first {
            case .success(let snapshot) where snapshot.canDisclose: next
            default: first
            }
        }
        let incoming =
            switch cached {
            case nil: latest.merging([element: current.sample]) { child, _ in child }
            case .some: latest
            }
        return Reading(capture: capture, previews: incoming)
    }

    static func remaining(until deadline: ContinuousClock.Instant) throws(AccessibilityError) -> Duration {
        switch ContinuousClock.now.duration(to: deadline) {
        case let remaining where remaining > .zero: remaining
        default: throw .unanswered
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ElementSnapshot.Field where Reference == Element {
    nonisolated func nextOffset(after returned: Int, requesting limit: Int) -> Int? {
        let (next, overflow) = offset.addingReportingOverflow(returned)
        switch (count, countError) {
        case (let total?, _) where error == nil && returned > 0 && !overflow && next < total: return next
        case (nil, .some) where error == nil && returned > 0 && !overflow && returned == limit: return next
        default: return nil
        }
    }
}

extension Hierarchy.Node where Reference == Element {
    fileprivate nonisolated var reading: Result<ElementSnapshot<Element>, AccessibilityError> {
        let sample = snapshot
        return switch error {
        case let error? where !sample.canDisclose: .failure(error)
        default: .success(sample)
        }
    }
}

extension Hierarchy where Reference == Element {
    nonisolated var rootReading: Result<ElementSnapshot<Element>, AccessibilityError> { rootNode?.reading ?? .failure(limits.first.map(AccessibilityError.incomplete) ?? .missing) }

    @concurrent func branchXML() async throws(AccessibilityError) -> (
        withheld: [Element: Result<ElementSnapshot<Element>, AccessibilityError>], xml: Result<String, AccessibilityError>, summary: String
    ) {
        try AccessibilityError.checkCancellation()
        let withheld: [Element: Result<ElementSnapshot<Element>, AccessibilityError>] =
            switch rootNode {
            case nil: [root: rootReading]
            case .some: Dictionary(nodes.lazy.map { ($0.id, $0.reading) }.filter { _, reading in (try? reading.get())?.canDisclose != true }) { first, _ in first }
            }
        let summary = ["Copied branch metadata XML", "\(visited) visited", limits.map(\.rawValue).joined(separator: ", ")].filter { !$0.isEmpty }.joined(separator: " · ")
        return (withheld, Result { () throws(AccessibilityError) in try xml(.metadata) }, summary)
    }

    nonisolated func xml(_ content: XMLContent) throws(AccessibilityError) -> String {
        var output = ""
        try writeXML(to: &output, content: content)
        return output
    }
}

extension Inspection {
    nonisolated struct Row: Identifiable, Sendable {
        struct Step: Hashable, Sendable {
            let element: Element
            let relationship: NSAccessibility.Attribute?
            let slot: Int
        }

        let id: [Step]
        let element: Element
        let capture: HierarchyCapture?
        let preview: Result<ElementSnapshot<Element>, AccessibilityError>?
        let withheld: Bool
        private let ancestorIndex: Int?

        var isLink: Bool { ancestorIndex != nil }
        var ancestor: [Step]? { ancestorIndex.map { Array(id[...$0]) } }
        var snapshot: ElementSnapshot<Element>? { try? preview?.get() }
        var location: String { id.last.flatMap { step in step.relationship.map { "\($0.rawValue)[\(step.slot)]" } } ?? "Root" }

        init(_ step: Step, beneath parent: [Step] = [], preview: Result<ElementSnapshot<Element>, AccessibilityError>? = nil, capture: HierarchyCapture? = nil) {
            element = step.element
            id = parent + [step]
            switch preview {
            case let reading? where (try? reading.get())?.canDisclose != true: (self.preview, self.capture, withheld) = (reading, nil, true)
            default: (self.preview, self.capture, withheld) = (capture?.sample ?? preview, capture, false)
            }
            ancestorIndex = parent.lastIndex { $0.element == step.element }
        }
    }
}

extension Outline where Item == Inspection.Row {
    func updating(_ previews: [Element: Result<ElementSnapshot<Element>, AccessibilityError>], replacing replacement: (id: Item.ID, capture: HierarchyCapture)?) -> Self {
        func occurrence(_ step: Item.Step, beneath parent: Item.ID) -> Item {
            let id = parent + [step]
            let previous = self[id]?.item
            return switch (previews[step.element], replacement) {
            case (let preview, let reading?) where reading.id == id: Item(step, beneath: parent, preview: preview ?? previous?.preview, capture: reading.capture)
            case (let preview?, _): Item(step, beneath: parent, preview: preview, capture: previous?.capture)
            case (nil, _): previous ?? Item(step, beneath: parent)
            }
        }
        let roots = rows.first?.id.first.map { [occurrence($0, beneath: [])] } ?? []
        return Self(roots) { row in
            switch row.capture {
            case _ where row.isLink || row.withheld: nil
            case let capture? where !capture.isBranch: nil
            default: row.capture?.page?.rows.map { occurrence($0, beneath: row.id) } ?? []
            }
        }
    }
}
