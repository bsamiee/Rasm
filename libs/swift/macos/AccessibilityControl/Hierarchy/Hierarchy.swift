internal import Algorithms
public import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
internal import Encoding
internal import Foundation
internal import MacOSSPI
internal import MemberwiseInit
internal import OrderedCollections
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct Hierarchy<Reference: Hashable & Sendable>: Sendable {
    public enum Mode: Hashable, Sendable {
        case perElement
        case bulk(required: Bool = false, returnsErrors: Bool = true, truncatesStrings: Bool = false)
    }

    @MemberwiseInit(.public) public struct Bounds: Hashable, Sendable {
        public var depth = 6
        public var nodes = 256
        public var attributes = 32
        public var items = 32
        public var boundaryReferences = 0
        public var valueDepth: Int? = nil
        public var valueItems: Int? = nil
        public var retries = 8
    }

    @MemberwiseInit(.public) public struct Request: Sendable {
        public var element: ElementSnapshotRequest = ElementSnapshotRequest(attributes: [.role, .subrole, .containsProtectedContent, .identifier, .title, .description, .position, .size])
        public var requiredAttributes: [NSAccessibility.Attribute] = []
        public var relationships: [NSAccessibility.Attribute] = [.children]
        public var excludingAttributes: Set<NSAccessibility.Attribute> = []
        public var excludingRoles: Set<NSAccessibility.Role> = []
        public var arrayOffsets: [NSAccessibility.Attribute: Int] = [:]
        public var scalarRelationships: Set<NSAccessibility.Attribute> = Element.Names.scalarRelationships
        public var bounds: Bounds = Bounds()
        public var timeout: Duration? = nil
        public var mode: Mode = .perElement
    }

    public enum Source: String, Codable, Sendable { case element, bulk, recovered }

    public struct Edge: Sendable {
        public let field: ElementSnapshot<Reference>.Field
        let index: Int

        public var attribute: NSAccessibility.Attribute { field.name }
        public var count: Int? { field.count }
        public var offset: Int { field.offset }

        public var references: [Reference?] {
            switch field.observation {
            case .value(.element(let target)): [target]
            case .value(.unresolved): [nil]
            case .value(.list(let items)): items.map { field.name == .sections ? $0.section?.object : $0.element }
            default: []
            }
        }

        public var elements: [Reference] { references.compactMap(\.self) }
    }

    @MemberwiseInit(.internal) public struct Node: Identifiable, Sendable {
        public let snapshot: ElementSnapshot<Reference>
        public let depth: Int
        public let source: Source
        public let relationships: Set<NSAccessibility.Attribute>
        public let error: AccessibilityError?
        public let limits: [TraversalLimit]
        @Init(default: []) public let stringTruncationRequested: Set<NSAccessibility.Attribute>

        public var id: Reference { snapshot.id }
        public var fields: [ElementSnapshot<Reference>.Field] { snapshot.observations }
        public var metadata: ElementMetadata { snapshot.metadata }
        public var edges: [Edge] { fields.enumerated().filter { relationships.contains($0.element.name) }.map { index, field in Edge(field: field, index: index) } }
        public var referenceFailures: [Int: [AccessibilityError]] { snapshot.referenceFailures }
    }

    public let root: Reference
    public let nodes: [Node]
    public let visited: Int
    public let limits: [TraversalLimit]
    private let positions: [Reference: Int]

    init(root: Reference, nodes: [Node], visited: Int? = nil, limits: [TraversalLimit]) {
        (self.root, self.nodes, self.visited, self.limits) = (root, nodes, visited ?? nodes.count, limits)
        positions = Dictionary(nodes.enumerated().map { index, node in (node.id, index) }) { first, _ in first }
    }

    public var rootNode: Node? { self[root] }

    public subscript(_ reference: Reference) -> Node? { positions[reference].map { nodes[$0] } }
}

private struct HierarchyReader: Sendable {
    struct Sample: Sendable {
        let fields: [ElementSnapshot<AXElementHandle>.Field]
        var metadata: ElementMetadata = .init()
        var source: Hierarchy<Element>.Source = .element
        var error: AccessibilityError?
        var hasOmittedAttributes = false
        var hasOmittedDetails = false
        var stringTruncationRequested: Set<NSAccessibility.Attribute> = []
        var protection: Result<Bool, AccessibilityError>?
    }

    private struct Projection: Sendable {
        let fields: [NSAccessibility.Attribute]
        let occurrences: [NSAccessibility.Attribute]
        let truncated: Bool
    }

    private let request: Hierarchy<Element>.Request
    private let priority: AccessibilityClient.Priority
    private let deadline: ContinuousClock.Instant?
    private let isProtecting: Bool
    private let showsRole: Bool
    let depth: Int
    private let arrayLimit: Int
    private let required: OrderedSet<NSAccessibility.Attribute>
    private let relationships: OrderedSet<NSAccessibility.Attribute>
    private let traversed: OrderedSet<NSAccessibility.Attribute>
    private let recovery: AttributeRecovery?

    init(_ stated: Hierarchy<Element>.Request, priority: AccessibilityClient.Priority, protecting: Bool, startingAt start: ContinuousClock.Instant) {
        var request = stated
        request.element.excludingProtectedContent = protecting
        request.element.checkingSettable = stated.element.checkingSettable.filter { !stated.excludingAttributes.contains($0) }
        request.element.counting = stated.element.counting.filter { !stated.excludingAttributes.contains($0) }
        (self.request, self.priority, isProtecting) = (request, priority, protecting)
        recovery = AttributeRecovery(retryingOmissions: request.element.retryingOmissions, protecting: protecting, limit: request.bounds.retries)
        deadline = [ProcessRequests.deadline, request.timeout.map { start.advanced(by: max(.zero, $0)) }].compactMap(\.self).min()
        (depth, arrayLimit) = (max(0, request.bounds.depth), max(0, request.bounds.items))
        let probes = request.element.requiredAttributes.union(request.excludingRoles.isEmpty ? [] : [.role])
        required = OrderedSet(request.requiredAttributes).subtracting(request.excludingAttributes).union(probes)
        relationships = OrderedSet(request.relationships).subtracting(request.excludingAttributes).subtracting(probes)
        traversed = depth > 0 && arrayLimit > 0 && request.bounds.nodes > 1 ? relationships.subtracting(request.scalarRelationships) : []
        showsRole = !request.excludingAttributes.contains(.role) && (request.requiredAttributes.contains(.role) || request.element.attributes?.contains(.role) != false)
    }

    func isExpired(at now: ContinuousClock.Instant) -> Bool { deadline.map { $0 <= now } == true }

    private func makeDecoding(width: Int) -> AttributeDecoding { .init(arrayLimit: width, depthLimit: request.bounds.valueDepth, itemLimit: request.bounds.valueItems) }

    private func selection(_ names: [NSAccessibility.Attribute]) -> Projection {
        let available = OrderedSet(names).subtracting(request.excludingAttributes).subtracting(relationships).subtracting(required)
        let selected = available.prefix(max(0, request.bounds.attributes))
        let demanded = required.subtracting(relationships)
        let internalNames = demanded.subtracting(names)
        let probes = request.requiredAttributes.filter(internalNames.contains) + internalNames.subtracting(request.requiredAttributes)
        let repeated = probes + names.filter { selected.contains($0) || demanded.contains($0) }
        return Projection(fields: demanded.elements + selected, occurrences: repeated + request.relationships.filter(relationships.contains), truncated: selected.count < available.count)
    }

    private func isVisible(_ name: NSAccessibility.Attribute, on role: NSAccessibility.Role?) -> Bool {
        switch name {
        case .role: showsRole
        case _ where isProtecting && contentProtectionAttributes.contains(name): true
        case _ where request.excludingAttributes.contains(name): false
        default: required.contains(name) || relationships.contains(name) || request.element.applies(name, to: role)
        }
    }

    private func isCollection(_ name: NSAccessibility.Attribute, offsets: [NSAccessibility.Attribute: Int]) -> Bool {
        switch name {
        case .role: false
        case _ where contentProtectionAttributes.contains(name): false
        case _ where relationships.contains(name): !request.scalarRelationships.contains(name)
        default: AXUIElement.isCollection(name) || offsets[name] != nil
        }
    }

    // --- [TRAVERSAL]

    func reading(
        _ visit: Traversal<Element, Hierarchy<Element>.Node>.Visit, bulk: [AXElementHandle: Sample]?, allowing: (@Sendable (Element) -> Bool)?,
        expanding: (@Sendable (Hierarchy<Element>.Node) -> Bool)?
    ) async throws(AccessibilityError) -> Traversal<Element, Hierarchy<Element>.Node>.Reading? {
        let root = visit.node
        let captured = bulk.map { $0[AXElementHandle(root.rawValue)] ?? Sample(fields: [], source: .bulk, error: .absent) }
        let childLimit = min(arrayLimit, max(visit.childLimit ?? 0, request.bounds.boundaryReferences))
        let asked = root.client.currentInstant()
        switch deadline {
        case let end? where asked >= end: return .init(expired: true)
        default: break
        }
        let own = root.requestTimeout(limitedTo: nil)
        let endsWithWalk = deadline.map { own == .zero || $0 <= asked.advanced(by: own) } == true
        let read = try await sample(root, captured: captured, childLimit: childLimit, offsets: visit.depth == 0 ? request.arrayOffsets : [:], startingAt: asked)
        try root.client.requireOpen()
        try (read.error?.cause == .cancelled ? read.error : nil)?.raise()
        let hasExpired = isExpired(at: root.client.currentInstant())
        let role = read.fields.first { $0.name == .role }?.observation.projected?.snapshotRole
        switch role {
        case _ where hasExpired && endsWithWalk && read.fields.isEmpty && read.error?.cause == .system(.timedOut): return .init(expired: true)
        case nil where !request.excludingRoles.isEmpty: return nil
        case let role? where request.excludingRoles.contains(role): return .init()
        default: break
        }
        let visible = read.fields.filter { isVisible($0.name, on: role) }.map { field in
            relationships.contains(field.name) ? field.limited(to: childLimit, scalar: request.scalarRelationships.contains(field.name)) : field
        }
        let references = OrderedSet(visible.flatMap { $0.observation.projected?.references ?? [] })
        let bindings = hasExpired ? [:] : root.bindings(for: references).filter { _, binding in binding[case: \.success].map { allowing?($0) != false } ?? true }
        let fields = visible.map { field in field.binding { bindings[$0] } }
        let fieldError = visible.firstNonNil { $0.failure(relationship: relationships.contains($0.name), childLimit: childLimit) }
        let error = read.error ?? fieldError ?? references.firstNonNil { bindings[$0]?[case: \.failure] }
        let isCut = childLimit < arrayLimit && read.fields.contains { relationships.contains($0.name) && $0.exceeds(childLimit) }
        let limits: OrderedDictionary<TraversalLimit, Bool> = [
            .attributes: read.hasOmittedAttributes, .array: read.hasOmittedDetails || fields.contains { $0.truncated || $0.exceeds(arrayLimit) },
            .edges: isCut && (visit.childLimit ?? 0) <= request.bounds.boundaryReferences, .deadline: hasExpired
        ]
        let node = Hierarchy<Element>.Node(
            snapshot: ElementSnapshot(id: root, observations: fields, metadata: read.metadata, protection: read.protection), depth: visit.depth, source: read.source, relationships: Set(relationships),
            error: error, limits: limits.elements.filter(\.value).map(\.key), stringTruncationRequested: read.stringTruncationRequested.intersection(fields.map(\.name)))
        let successors = node.edges.flatMap(\.elements).filter { $0 != root }
        let isExpanded = !hasExpired && !isExpired(at: root.client.currentInstant()) && expanding?(node) != false
        let isComplete =
            error == nil && bindings.count == references.count && read.metadata.failures.isEmpty
            && fields.allSatisfy { field in field.isComplete(arrayLimit: arrayLimit, childLimit: childLimit, relationships: relationships) }
        return .init(
            children: isExpanded && visit.depth < depth ? successors : [], isTruncated: isExpanded && (isCut || visit.depth == depth && !successors.isEmpty), match: node, isComplete: isComplete,
            expired: hasExpired)
    }

    private func access<Value: Sendable>(
        _ root: Element, startingAt asked: ContinuousClock.Instant, _ operation: @escaping @Sendable (AXUIElement) throws(AccessibilityError) -> Value
    ) async throws(AccessibilityError) -> Value {
        try await ProcessRequests.withDeadline(deadline) { () async throws(AccessibilityError) in try await root.access(priority: priority, startingAt: asked, operation) }
    }

    // --- [ELEMENTS]

    private func sample(
        _ root: Element, captured: Sample?, childLimit: Int, offsets: [NSAccessibility.Attribute: Int], startingAt asked: ContinuousClock.Instant
    ) async throws(AccessibilityError) -> Sample {
        let previous = captured ?? Sample(fields: [])
        let missing = Set(
            previous.fields.filter { field in
                let limit = relationships.contains(field.name) ? childLimit : arrayLimit
                return switch field.observation {
                case .malformed: true
                case .missing: field.count == nil || limit > 0
                case .value(.list(let items)): field.count.map { items.count < min($0 - field.offset, limit) } == true
                default: field.observation.isOmitted && (required.contains(field.name) || contentProtectionAttributes.contains(field.name) || request.element.retryingOmissions)
                }
            }.map(\.name))
        switch (captured, request.mode) {
        case (let row?, .bulk(required: true, returnsErrors: _, truncatesStrings: _)): return row
        case (let row?, _) where row.error == nil && missing.isEmpty: return row
        default: break
        }
        let recovering = previous.error != nil && missing.isEmpty ? Set(previous.fields.map(\.name)) : missing
        do throws(AccessibilityError) {
            return try await access(root, startingAt: asked) { element throws(AccessibilityError) in
                try read(element, previous: captured, recovering: recovering, childLimit: childLimit, offsets: offsets)
            }
        } catch where error.cause != .cancelled {
            var result = previous
            result.error = error
            return result
        }
    }

    private func read(
        _ element: AXUIElement, previous: Sample?, recovering: Set<NSAccessibility.Attribute>, childLimit: Int, offsets: [NSAccessibility.Attribute: Int]
    ) throws(AccessibilityError) -> Sample {
        let decoding = makeDecoding(width: arrayLimit)
        let prior = (previous?.fields ?? []).keyed(by: \.name) { _, first, _ in first }
        func needsRead(_ name: NSAccessibility.Attribute) -> Bool { prior[name] == nil || recovering.contains(name) }
        let sampling = try element.sampled(
            protecting: isProtecting, decoding: decoding,
            reading: { opening throws(AccessibilityError) -> (AXUIElement.Attributes, (Projection, [NSAccessibility.Attribute], [NSAccessibility.Attribute]?)) in
                let advertised = request.element.attributes == nil ? try element.attributeNames() : nil
                let projection = selection(request.element.attributes ?? advertised ?? [])
                let (ordinary, paged) = projection.fields.filter(needsRead).partitioned { isCollection($0, offsets: offsets) || prior[$0]?.observation.projected?.list != nil }
                let probe = ordinary.allSatisfy(contentProtectionAttributes.contains) ? opening : nil
                let batch = probe ?? element.attributes(ordinary, recovery: recovery, required: Set(required).union(contentProtectionAttributes), decoding: decoding, advertised: advertised)
                return (batch, (projection, paged, advertised))
            },
            extending: { batch, scope -> (content: (projection: Projection, pages: [ElementSnapshot<AXElementHandle>.Field], metadata: ElementMetadata, truncated: Bool), isExtended: Bool) in
                let (projection, paged, advertised) = scope
                let isIncluded = request.excludingRoles.isEmpty || batch.snapshotRole.map(request.excludingRoles.contains) == false
                let pages = (paged + relationships.elements).filter { isIncluded && needsRead($0) }.map { name in
                    let width = relationships.contains(name) ? childLimit : arrayLimit
                    return element.observedField(
                        name, offset: offsets[name, default: 0], limit: relationships.contains(name) && request.scalarRelationships.contains(name) ? nil : width, decoding: decoding)
                }
                let (metadata, truncated) =
                    isIncluded
                    ? element.snapshotMetadata(for: request.element, from: batch, limit: arrayLimit, advertised: advertised, excluding: request.excludingAttributes)
                    : (metadata: ElementMetadata(), truncated: false)
                return (content: (projection: projection, pages: pages, metadata: metadata, truncated: truncated), isExtended: !pages.isEmpty || metadata != ElementMetadata())
            })
        switch sampling {
        case .withheld(let evidence):
            let claim = Result(catching: evidence.isProtected)
            return Sample(fields: Result(catching: evidence.answered)[case: \.success]?.protectionFields ?? [], error: claim[case: \.failure], protection: claim)
        case .disclosed(let batch, let confirmation, let content):
            let projection = content.projection
            let fetched = content.pages.keyed(by: \.name)
            func observed(_ name: NSAccessibility.Attribute) -> ElementSnapshot<AXElementHandle>.Field? { fetched[name] ?? confirmation?[name] ?? batch[name] }
            func failure(_ name: NSAccessibility.Attribute) -> AccessibilityError? { observed(name)?.failure(relationship: relationships.contains(name), childLimit: childLimit) }
            let retained = prior.filter { name, field in !recovering.contains(name) || failure(name) != nil && field.observation.projected != nil }
            let pageError = content.pages.firstNonNil { page in [page.error, page.countError].compactMap(\.self).first { !$0.isAbsent || retained[page.name] != nil } }
            let retainedError = projection.fields.firstNonNil { name in retained[name] != nil && recovering.contains(name) ? failure(name) : nil }
            let sampled = ElementSnapshot.protection(in: (confirmation ?? batch).fields) ?? previous?.protection
            return Sample(
                fields: projection.occurrences.compactMap { name in retained[name] ?? observed(name) }, metadata: content.metadata, source: previous?.source == .bulk ? .recovered : .element,
                error: Result(catching: batch.answered)[case: \.failure] ?? pageError ?? retainedError, hasOmittedAttributes: projection.truncated,
                hasOmittedDetails: content.truncated || previous?.hasOmittedDetails == true, stringTruncationRequested: previous?.stringTruncationRequested.intersection(retained.keys) ?? [],
                protection: previous?.protection == .success(true) ? .success(true) : sampled)
        }
    }

    // --- [BULK_READS]

    private var maximumBulkNodes: Int? {
        let width = arrayLimit.multipliedReportingOverflow(by: traversed.count)
        return switch width.partialValue {
        case 0 where !width.overflow: 1
        case _ where width.overflow || depth >= request.bounds.nodes: nil
        case 1: depth + 1
        case let factor:
            sequence(first: (remaining: depth, nodes: 1)) { level in
                switch level.nodes {
                case let size where size <= (request.bounds.nodes - 1) / factor: (remaining: level.remaining - 1, nodes: 1 + level.nodes * factor)
                default: nil
                }
            }.first { $0.remaining == 0 }?.nodes
        }
    }

    private var bulkAttributes: [NSAccessibility.Attribute]? {
        let isPlain = !isProtecting && request.element == ElementSnapshotRequest(attributes: request.element.attributes, retryingOmissions: request.element.retryingOmissions)
        let asked = relationships.union(required).union(request.element.attributes ?? [])
        let isPaged = request.arrayOffsets.contains { name, offset in offset > 0 && asked.contains(name) && isCollection(name, offsets: request.arrayOffsets) }
        let expandsScalars = depth > 0 && request.bounds.nodes > 1 && !request.scalarRelationships.isDisjoint(with: relationships)
        return isPlain && !isPaged && !expandsScalars && request.excludingRoles.isEmpty && ax_ui_element_hierarchy_is_available() ? request.element.attributes : nil
    }

    func bulk(from root: Element) async throws(AccessibilityError) -> [AXElementHandle: Sample]? {
        switch request.mode {
        case .bulk(let isRequired, let returnsErrors, let truncatesStrings) where request.bounds.nodes > 0:
            do throws(AccessibilityError) {
                let projection = try selection(bulkAttributes.required(or: .unsupported))
                let capacity = try maximumBulkNodes.required(or: .unsupported)
                return try await access(root, startingAt: root.client.currentInstant()) { element throws(AccessibilityError) in
                    try copy(element, projection, capacity: capacity, returningErrors: returnsErrors, truncatingStrings: truncatesStrings)
                }
            } catch where error.cause == .system(.timedOut) && isExpired(at: root.client.currentInstant()) || !isRequired && (error.isAbsent || error.cause == .malformed) { return nil }
        case .bulk, .perElement: return nil
        }
    }

    private func copy(_ element: AXUIElement, _ projection: Projection, capacity: Int, returningErrors: Bool, truncatingStrings: Bool) throws(AccessibilityError) -> [AXElementHandle: Sample] {
        let attributes = projection.fields + relationships.elements
        let (levels, width) =
            switch (traversed.first, attributes.count) {
            case (nil, relationships.count): (0, min(arrayLimit, max(0, request.bounds.boundaryReferences)))
            case (nil, _): (0, arrayLimit)
            case (.some, _): (depth, arrayLimit)
            }
        let options: [CFString: Any] = [
            kAXUIElementCopyHierarchyArrayAttributesKey: traversed.map(\.rawValue),
            kAXUIElementCopyHierarchySkipInspectionForAttributesKey: attributes.filter { !traversed.contains($0) }.map(\.rawValue), kAXUIElementCopyHierarchyMaxArrayCountKey: width,
            kAXUIElementCopyHierarchyMaxDepthKey: levels, kAXUIElementCopyHierarchyReturnAttributeErrorsKey: returningErrors, kAXUIElementCopyHierarchyTruncateStringsKey: truncatingStrings
        ]
        let (status, result) = try element.readOutcome(CFTypeRef?.none) { output in unsafe _AXUIElementCopyHierarchy(element, attributes.map(\.rawValue) as CFArray, options as CFDictionary, &output) }
        try status.check()
        let rows = try (result as? NSDictionary).required()
        try AccessibilityError.require(rows.count <= capacity, .malformed)
        return Dictionary(
            try rows.map { key, value throws(AccessibilityError) -> (AXElementHandle, Sample) in
                let raw = try AXUIElement.decode(key as CFTypeRef).required()
                let sample = (value as? NSDictionary).map { row -> Sample in
                    let decoding = makeDecoding(width: width)
                    let values = attributes.map { decode(row[$0.rawValue], as: $0, offsets: raw == element ? request.arrayOffsets : [:], decoding: decoding) }
                    let sampled = values.keyed(by: \.name)
                    let marker = row[kAXUIElementCopyHierarchyIncompleteResultKey] as CFTypeRef?
                    let failure: AccessibilityError? =
                        switch marker.flatMap({ AttributeValue<AXElementHandle>.decode($0)?.bool }) {
                        case false?: nil
                        case true?: .missing
                        case nil: marker == nil ? nil : .malformed
                        }
                    let truncated = values.filter { truncatingStrings && $0.observation.holdsText }
                    return Sample(
                        fields: projection.occurrences.compactMap { sampled[$0] }, source: .bulk, error: failure, hasOmittedAttributes: projection.truncated, hasOmittedDetails: decoding.truncated,
                        stringTruncationRequested: Set(truncated.map(\.name)), protection: ElementSnapshot.protection(in: values))
                }
                return (AXElementHandle(raw), sample ?? Sample(fields: [], source: .bulk, error: .malformed))
            }
        ) { first, _ in first }
    }

    private func decode(_ wrapper: Any?, as name: NSAccessibility.Attribute, offsets: [NSAccessibility.Attribute: Int], decoding: AttributeDecoding) -> ElementSnapshot<AXElementHandle>.Field {
        let scalar: Bool? =
            switch name {
            case _ where relationships.contains(name): request.scalarRelationships.contains(name)
            case _ where isCollection(name, offsets: offsets): false
            default: nil
            }
        let record = wrapper as? NSDictionary
        let reported = record?[kAXUIElementCopyHierarchyResultCountKey]
        let count = (reported as? NSNumber).flatMap { AttributeValue<AXElementHandle>.decode($0)?.index }
        let error = record?[kAXUIElementCopyHierarchyResultErrorKey]
        let code = (error as? NSNumber).flatMap { JSONValue($0).integer }.flatMap(Int32.init(exactly:)).map(OpenEnum<AXError>.init(rawValue:))
        let value = record?[kAXUIElementCopyHierarchyResultValueKey] as CFTypeRef?
        let field = ElementSnapshot<AXElementHandle>.Field(name, answer: .success, raw: value, decoding: decoding)
        let observation: AttributeObservation<AXElementHandle> =
            switch (error, code, value) {
            case _ where wrapper == nil: .missing
            case _ where record == nil || reported != nil && count == nil: .malformed
            case (.some, _, .some), (_, .known(.success)?, _): .malformed
            case (_, .known(let status)?, _): .init(answer: status, raw: nil)
            case (_, .unknown(let raw)?, _): .value(.refused(error: .unknown(raw)))
            case (.some, _, _): .malformed
            case (nil, _, .some) where field.count.map { $0 > min(decoding.arrayLimit, count ?? .max) } == true: .malformed
            case (nil, _, .some): field.observation
            case (nil, _, nil) where scalar != true && (count == 0 || count != nil && decoding.arrayLimit == 0): .value(.list(values: []))
            case (nil, _, nil): .missing
            }
        return ElementSnapshot<AXElementHandle>.Field(name: name, observation: observation, count: count, truncated: field.truncated).limited(to: decoding.arrayLimit, scalar: scalar)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Element {
    public func hierarchy(
        _ request: Hierarchy<Self>.Request = .init(), priority: AccessibilityClient.Priority = .medium, allowing: (@Sendable (Self) -> Bool)? = nil,
        expanding: (@Sendable (Hierarchy<Self>.Node) -> Bool)? = nil, file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) -> Hierarchy<Self> {
        do throws(AccessibilityError) {
            try client.requireOpen()
            let start = client.currentInstant()
            let isAllowed = allowing?(self) != false
            let reader = HierarchyReader(request, priority: priority, protecting: request.element.excludingProtectedContent || allowing != nil || expanding != nil, startingAt: start)
            let bulk = isAllowed && !reader.isExpired(at: client.currentInstant()) ? try await reader.bulk(from: self) : nil
            let hasExpired = isAllowed && reader.isExpired(at: client.currentInstant())
            let cuts: [(reason: TraversalLimit, reached: Bool)] = [(.unavailable, !isAllowed), (.deadline, hasExpired)]
            let traversal = try await Traversal<Self, Hierarchy<Self>.Node>(
                from: isAllowed ? [self] : [], levels: reader.depth, offset: 0, limit: .max, budget: request.bounds.nodes, cuts: OrderedSet(cuts.filter(\.reached).map(\.reason)), includingRoot: true
            ).completed(maxConcurrent: client.policy.maxConcurrentRequests) { visits async throws(AccessibilityError) in
                try client.requireOpen()
                return try await visits.concurrentMap(maxConcurrent: visits.count) { visit async throws(AccessibilityError) in
                    try await reader.reading(visit, bulk: bulk, allowing: allowing, expanding: expanding)
                }
            }
            let nodes: [Hierarchy<Self>.Node] = Array(traversal.matches)
            let limits = OrderedSet(traversal.limits).union(nodes.flatMap(\.limits))
            try client.requireOpen()
            return Hierarchy(root: self, nodes: nodes, visited: traversal.visited, limits: limits.elements)
        } catch { throw error.located(file: file, line: line) }
    }
}

extension ElementSnapshot.Field where Reference == AXElementHandle {
    fileprivate func limited(to limit: Int, scalar: Bool?) -> Self {
        switch observation {
        case .value(.truncated), .value(.unresolved), .value(.refused): self
        case .value(.element) where scalar == true && (count ?? 1) == 1:
            .init(name: name, observation: limit == 0 ? .missing : observation, count: 1, error: error, countError: countError, truncated: truncated)
        case .value(.list(let items)) where scalar != true:
            switch items.count {
            case let received where count.map({ $0 - offset < received }) == true: projecting(.malformed)
            case ...limit: self
            default: projecting(.value(.list(values: Array(items.prefix(limit)))))
            }
        case .value where scalar != nil: projecting(.malformed)
        case .missing where scalar == false && limit == 0 && count != nil: projecting(.value(.list(values: [])))
        default: self
        }
    }

    fileprivate func failure(relationship: Bool, childLimit: Int) -> AccessibilityError? {
        let reported = error.flatMap { $0.isAbsent ? nil : $0 }
        let observed: AccessibilityError? =
            switch observation {
            case .refused(let status) where !status.isAbsent || (count ?? 0) > offset: observation.failure
            case .missing where relationship && childLimit == 0 && count != nil: nil
            case .null where (count ?? 0) <= offset: nil
            case .unanswered, .missing, .null, .malformed: observation.failure
            case .value(.list(let items)) where relationship && name != .sections: items.firstNonNil { $0.reference[case: \.failure] }
            case .value(.malformed): .malformed
            default: nil
            }
        return reported ?? observed
    }
}

extension ElementSnapshot.Field {
    fileprivate func exceeds(_ limit: Int) -> Bool { count.map { $0 - offset > limit } ?? ((observation.projected?.list?.count ?? 0) > limit || nextOffset(requesting: limit) != nil) }

    fileprivate func isComplete(arrayLimit: Int, childLimit: Int, relationships: OrderedSet<NSAccessibility.Attribute>) -> Bool {
        let relationship = relationships.contains(name)
        switch observation {
        case .missing where relationship && childLimit == 0 && count != nil: return true
        case .missing, .unanswered, .malformed: return false
        case .refused(let status): return status.isAbsent && (count ?? 0) <= offset
        case .value(.list(let items)):
            let (limit, valid) =
                switch name {
                case _ where !relationship: (arrayLimit, items.allSatisfy(\.isComplete))
                case .sections: (childLimit, items.allSatisfy { $0.isComplete && $0.section != nil })
                default: (childLimit, items.allSatisfy { $0.element != nil })
                }
            return valid && (count.map { items.count == min(limit, $0 - offset) } ?? (items.count < limit))
        case .value(let value): return value.isComplete && (!relationship || value.element != nil)
        case .null: return (count ?? 0) <= offset
        }
    }
}

extension AttributeObservation {
    fileprivate var holdsText: Bool {
        switch self {
        case .value(.text), .value(.attributedText), .value(.record), .value(.list): true
        default: false
        }
    }
}

extension AttributeValue {
    var isComplete: Bool {
        switch self {
        case .malformed, .refused, .unresolved, .truncated: false
        case .list(let values): values.allSatisfy(\.isComplete)
        case .record(let fields): fields.values.allSatisfy(\.isComplete)
        case .attributedText(let text): text.runs.allSatisfy { $0.attributes.values.allSatisfy(\.isComplete) }
        default: true
        }
    }
}
