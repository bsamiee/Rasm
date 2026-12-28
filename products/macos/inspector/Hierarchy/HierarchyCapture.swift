internal import AccessibilityControl
internal import AppKit
internal import Concurrency
internal import Interface

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated struct HierarchyCapture: Sendable {
    enum Export: Equatable, Sendable {
        case metadata, sample, branch
        case value(String)
    }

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
            return hasMore && capacity > 0 ? next..<(next + capacity) : nil
        }
    }

    struct Reading: Sendable {
        let capture: HierarchyCapture
        let previews: [Element: Result<ElementSnapshot<Element>, AccessibilityError>]
    }

    static let attributes: [NSAccessibility.Attribute] = [
        .value, .valueDescription, .selectedText, .selectedTextRange, .numberOfCharacters, .placeholderValue, .role, .title, .identifier, .roleDescription, .description, .help, .position, .size,
        .enabled, .focused, .selected, .expanded, .minValue, .maxValue
    ]
    static let capabilities: ElementSnapshotRequest.Details = [.attributeNames, .parameterizedAttributes, .actionDescriptions, .settableValue]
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
        max(childCount ?? 0, page?.rows.count ?? childrenEdge?.references.count ?? 0) > 0 || page?.hasMore == true || page == nil && childrenField?.countError?.isAbsent == false
    }
    var isIncomplete: Bool { issue != nil || page?.isIncomplete == true }

    @concurrent static func read(
        _ element: Element, client: AccessibilityClient, reusing cached: Self?, children: Range<Int>?, excluding destroyed: Set<Element>, timeout: Duration
    ) async throws(AccessibilityError) -> Reading {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let offset = children?.lowerBound ?? 0
        let limit = children?.count ?? 0
        let (fields, details): ([NSAccessibility.Attribute], ElementSnapshotRequest.Details) =
            switch cached {
            case nil: (attributes, capabilities)
            case .some: ([], [])
            }
        let graph = try await element.hierarchy(
            .init(
                attributes: fields, maxDepth: 0, maxNodes: 1, maxArrayCount: max(pageSize, limit), maxBoundaryReferences: limit, arrayOffsets: [.children: offset], timeout: remaining(until: deadline),
                excludingProtectedContent: true, details: details))
        let current = Self(graph: graph, sample: graph.rootReading, page: nil)
        return switch current.sample {
        case .success(let snapshot) where snapshot.canDisclose && limit > 0 && (cached != nil || current.isBranch):
            try await current.readPage(offset: offset, limit: limit, client: client, reusing: cached, excluding: destroyed, deadline: deadline)
        default: Reading(capture: current, previews: [element: current.sample])
        }
    }

    private func readPage(
        offset: Int, limit: Int, client: AccessibilityClient, reusing cached: Self?, excluding destroyed: Set<Element>, deadline: ContinuousClock.Instant
    ) async throws(AccessibilityError) -> Reading {
        let element = graph.root
        let edge = childrenEdge
        let field = childrenField
        let reported = edge?.count
        let start = edge?.offset ?? offset
        let slots = edge?.references ?? []
        let next = start + slots.count
        let error: AccessibilityError? =
            switch (field?.error, slots.isEmpty) {
            case (nil, true) where reported.map({ start < $0 }) == true: issue ?? .missing
            case (nil, true) where field == nil: issue
            case (let error, _): error
            }
        switch (cached, slots.isEmpty, error ?? field?.countError) {
        case (.some, true, let failure?) where !failure.isAbsent || error != nil: throw failure
        default: break
        }
        let rows = slots.enumerated().compactMap { index, child in child.map { Inspection.Row.Step(element: $0, relationship: .children, slot: start + index) } }
        let retained = cached?.page?.rows.prefix { $0.slot < start } ?? []
        let page = Page(
            rows: Array(retained) + rows, next: next, reported: reported, lastReported: reported ?? cached?.page?.lastReported ?? cached?.childCount,
            hasMore: field?.nextOffset(requesting: limit) != nil, error: error, countError: field?.countError)
        let original = cached ?? self
        let capture = Self(graph: original.graph, sample: original.sample, page: page)
        try AccessibilityError.checkCancellation()
        let batch = rows.filter { ($0.element != element || cached != nil) && !destroyed.contains($0.element) }.map { ($0.element, Self.preview) }
        let previews: [Result<ElementSnapshot<Element>, AccessibilityError>] =
            switch ContinuousClock.now.duration(to: deadline) {
            case _ where batch.isEmpty: []
            case let remaining where remaining > .zero: await client.snapshots(batch, timeout: remaining)
            default: batch.map { _ in .failure(.unanswered) }
            }
        try AccessibilityError.checkCancellation()
        let latest = Dictionary(zip(batch.lazy.map(\.0), previews)) { first, _ in first }
        return switch cached {
        case nil: Reading(capture: capture, previews: latest.merging([element: sample]) { child, _ in child })
        case .some: Reading(capture: capture, previews: latest)
        }
    }

    static func remaining(until deadline: ContinuousClock.Instant) throws(AccessibilityError) -> Duration {
        switch ContinuousClock.now.duration(to: deadline) {
        case let remaining where remaining > .zero: remaining
        default: throw .unanswered
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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

    @concurrent func export(
        _ kind: HierarchyCapture.Export, excluding destroyed: Set<Element>, timeout: Duration
    ) async throws(AccessibilityError) -> (withheld: [Element: Result<ElementSnapshot<Element>, AccessibilityError>], payload: Result<String, AccessibilityError>?, summary: String) {
        try AccessibilityError.checkCancellation()
        let graph: Self
        let content: XMLContent
        let summary: String
        switch kind {
        case .metadata: (graph, content, summary) = (self, .metadata, "Copied captured metadata XML.")
        case .sample, .value:
            let evidence = await Result { () async throws(AccessibilityError) in try await root.snapshot(.init(attributes: [], excludingProtectedContent: true), timeout: timeout) }
            switch (evidence, kind) {
            case (.success(let current), .value(let text)) where current.canDisclose: return ([:], .success(text), "Copied value to this Mac.")
            case (.success(let current), .sample) where current.canDisclose: (graph, content, summary) = (self, .unprotected, "Copied the captured sample to this Mac.")
            default: return ([root: evidence], nil, "The sample could not be disclosed.")
            }
        case .branch:
            let request = Request(
                attributes: [.role, .position, .size, .enabled, .focused, .selected, .expanded], maxDepth: 2, maxArrayCount: HierarchyCapture.pageSize, timeout: timeout,
                excludingProtectedContent: true)
            graph = try await root.hierarchy(request, allowing: { !destroyed.contains($0) })
            content = .metadata
            summary = ["Copied fresh branch metadata XML", "\(graph.visited) visited", graph.limits.map(\.rawValue).joined(separator: ", ")].filter { !$0.isEmpty }.joined(separator: " · ")
        }
        let withheld: [Element: Result<ElementSnapshot<Element>, AccessibilityError>] =
            switch graph.rootNode {
            case nil: [root: graph.rootReading]
            case .some: Dictionary(graph.nodes.lazy.map { ($0.id, $0.reading) }.filter { _, reading in (try? reading.get())?.canDisclose != true }) { first, _ in first }
            }
        try AccessibilityError.checkCancellation()
        let xml = Result { () throws(AccessibilityError) in
            var output = ""
            try graph.writeXML(to: &output, content: content)
            return output
        }
        return (withheld, xml, summary)
    }
}

extension Inspection {
    nonisolated struct Row: Identifiable, Sendable {
        struct Step: Hashable, Sendable {
            let element: Element
            let relationship: NSAccessibility.Attribute?
            let slot: Int

            var location: String {
                switch relationship {
                case .focusedUIElement?: NSAccessibility.Attribute.focusedUIElement.rawValue
                case let name?: "\(name.rawValue)[\(slot)]"
                case nil: "Root"
                }
            }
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
        var location: String { id.map(\.location).joined(separator: " › ") }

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
    func updating(_ previews: [Element: Result<ElementSnapshot<Element>, AccessibilityError>], replacing replacement: (id: Item.ID, capture: HierarchyCapture)? = nil, focus: Element? = nil) -> Self {
        func occurrence(_ step: Item.Step, beneath parent: Item.ID) -> Item {
            let id = parent + [step]
            let previous = self[id]?.item
            return switch (previews[step.element], replacement) {
            case (let preview, let reading?) where reading.id == id: Item(step, beneath: parent, preview: preview ?? previous?.preview, capture: reading.capture)
            case (let preview?, _): Item(step, beneath: parent, preview: preview, capture: previous?.capture)
            case (nil, _): previous ?? Item(step, beneath: parent)
            }
        }
        let existing = children(of: nil).compactMap(\.first)
        let roots: [Item.Step] =
            switch focus {
            case let target?: Array(existing.prefix(1)) + [.init(element: target, relationship: .focusedUIElement, slot: 0)]
            case nil: existing
            }
        return Self(roots.map { occurrence($0, beneath: []) }) { row in
            switch row.capture {
            case _ where row.isLink || row.withheld: nil
            case let capture? where !capture.isBranch: nil
            default: row.capture?.page?.rows.map { occurrence($0, beneath: row.id) } ?? []
            }
        }
    }
}
