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

        public var elements: [Reference] { attribute == .sections ? references.compactMap(\.self) : field.observation.projected?.elements ?? [] }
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
        public var edges: [Edge] { fields.compactMap { relationships.contains($0.name) ? Edge(field: $0) : nil } }
        public var referenceFailures: [Int: [AccessibilityError]] { snapshot.referenceFailures }
    }

    public let root: Reference
    public let nodes: [Node]
    public let visited: Int
    public let limits: [TraversalLimit]
    private let positions: [Reference: Int]

    init(root: Reference, nodes: [Node], visited: Int? = nil, limits: [TraversalLimit]) {
        (self.root, self.nodes, self.visited, self.limits) = (root, nodes, visited ?? nodes.count, limits)
        positions = Dictionary(nodes.enumerated().lazy.map { index, node in (node.id, index) }) { first, _ in first }
    }

    public var rootNode: Node? { self[root] }

    public subscript(_ reference: Reference) -> Node? { positions[reference].map { nodes[$0] } }
}

private struct HierarchyReader: Sendable {
    struct Sample: Sendable {
        var fields: [ElementSnapshot<AXElementHandle>.Field]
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
    let deadline: ContinuousClock.Instant?
    private var projection: Projection?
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
        (self.request, self.priority) = (request, priority)
        recovery = AttributeRecovery(retryingOmissions: request.element.retryingOmissions, protecting: protecting, limit: request.bounds.retries)
        deadline = ProcessRequests.traversalDeadline(after: request.timeout, startingAt: start)
        (depth, arrayLimit) = (max(0, request.bounds.depth), max(0, request.bounds.items))
        let probes = request.element.requiredAttributes.union(request.excludingRoles.isEmpty ? [] : [.role])
        required = OrderedSet(request.requiredAttributes).subtracting(request.excludingAttributes).union(probes)
        relationships = OrderedSet(request.relationships).subtracting(request.excludingAttributes).subtracting(probes)
        traversed = depth > 0 && arrayLimit > 0 && request.bounds.nodes > 1 ? relationships.subtracting(request.scalarRelationships) : []
        showsRole = !request.excludingAttributes.contains(.role) && (request.requiredAttributes.contains(.role) || request.element.attributes?.contains(.role) != false)
        projection = request.element.attributes.map(selection)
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
        case _ where request.element.excludingProtectedContent && contentProtectionAttributes.contains(name): true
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
        let asked = root.client.currentInstant()
        let captured = bulk.map { $0[AXElementHandle(root.rawValue)] ?? Sample(fields: [], source: .bulk, error: .absent) }
        let childLimit = min(arrayLimit, max(visit.childLimit ?? 0, request.bounds.boundaryReferences))
        let read =
            isExpired(at: asked)
            ? Sample(fields: [], error: .system(.timedOut))
            : try await sample(root, captured: captured, childLimit: childLimit, offsets: visit.depth == 0 ? request.arrayOffsets : [:], startingAt: asked)
        try root.client.requireOpen()
        try AccessibilityError.require(read.error?.cause != .cancelled, .cancelled)
        let hasExpired = isExpired(at: root.client.currentInstant())
        let walkTimedOut = hasExpired && root.expires(with: deadline, startingAt: asked)
        let probe = read.fields.first { $0.name == .role }
        let role = probe?.observation.projected?.snapshotRole
        let roleError: AccessibilityError?
        switch role {
        case _ where walkTimedOut && read.error?.cause == .system(.timedOut) && read.fields.isEmpty: return .init(expired: true)
        case nil where !request.excludingRoles.isEmpty && read.protection == .success(true): return nil
        case nil where !request.excludingRoles.isEmpty: roleError = probe?.error ?? probe?.observation.failure ?? (probe == nil ? .missing : .malformed)
        case let role? where request.excludingRoles.contains(role): return .init(expired: hasExpired)
        default: roleError = nil
        }
        let visible: [ElementSnapshot<AXElementHandle>.Field] = read.fields.lazy.filter { roleError == nil && isVisible($0.name, on: role) }.map { field in
            relationships.contains(field.name) ? field.limited(to: childLimit, scalar: request.scalarRelationships.contains(field.name)) : field
        }
        let references = OrderedSet(visible.lazy.flatMap { $0.observation.projected?.references ?? [] })
        let bindings = hasExpired ? [:] : root.bindings(for: references, until: deadline, allowing: allowing)
        let fields = visible.map { field in field.binding { bindings[$0] } }
        let failure = visible.firstNonNil { $0.failure(relationship: relationships.contains($0.name), childLimit: childLimit) }
        let error = read.error ?? roleError ?? failure ?? references.firstNonNil { bindings[$0]?.failure }
        let isCut = childLimit < arrayLimit && visible.contains { relationships.contains($0.name) && $0.exceeds(childLimit) }
        let snapshot = ElementSnapshot(id: root, observations: fields, metadata: read.metadata, protection: read.protection)
        let truncation = read.stringTruncationRequested.intersection(fields.lazy.map(\.name))
        func node(expired: Bool) -> Hierarchy<Element>.Node {
            let limits: [TraversalLimit?] = [
                read.hasOmittedAttributes ? .attributes : nil, read.hasOmittedDetails || fields.contains { $0.truncated || $0.exceeds(arrayLimit) } ? .array : nil,
                isCut && (visit.childLimit ?? 0) <= request.bounds.boundaryReferences ? .edges : nil, expired ? .deadline : nil
            ]
            return .init(
                snapshot: snapshot, depth: visit.depth, source: read.source, relationships: Set(relationships), error: error, limits: limits.compactMap(\.self), stringTruncationRequested: truncation)
        }
        let expired = hasExpired || isExpired(at: root.client.currentInstant())
        let capturedNode = node(expired: expired)
        let isExpanded = !expired && roleError == nil && expanding?(capturedNode) != false
        func failed(_ error: AccessibilityError) -> Bool { !walkTimedOut || error.cause != .system(.timedOut) }
        let complete =
            error.map(failed) != true && !read.metadata.failures.contains(where: failed) && (expired || bindings.count == references.count)
            && visible.allSatisfy { $0.error.map(failed) == false || $0.isComplete(arrayLimit: arrayLimit, childLimit: childLimit, relationships: relationships) }
        let ends = expired || isExpired(at: root.client.currentInstant())
        return .init(
            children: isExpanded && !ends ? capturedNode.edges.flatMap(\.elements) : [], isTruncated: isExpanded && isCut, match: ends && !expired ? node(expired: true) : capturedNode,
            isComplete: complete, expired: ends)
    }

    // --- [ELEMENTS]

    private func sample(
        _ root: Element, captured: Sample?, childLimit: Int, offsets: [NSAccessibility.Attribute: Int], startingAt asked: ContinuousClock.Instant
    ) async throws(AccessibilityError) -> Sample {
        let previous: Sample
        switch (captured, request.mode) {
        case (let row?, .bulk(required: true, returnsErrors: _, truncatesStrings: _)): return row
        case (let row?, _): previous = row
        case (nil, _): previous = Sample(fields: [])
        }
        let recovering = Set(
            previous.fields.lazy.filter { field in
                let limit = relationships.contains(field.name) ? childLimit : arrayLimit
                return switch field.observation {
                case .malformed: true
                case .missing: field.count == nil || limit > 0
                case .value(.list(let items)): field.count.map { items.count < min($0 - field.offset, limit) } == true
                default: field.observation.isOmitted && (required.contains(field.name) || contentProtectionAttributes.contains(field.name) || request.element.retryingOmissions)
                }
            }.map(\.name))
        let complete = captured != nil && recovering.isEmpty && (previous.error == nil || !previous.fields.isEmpty)
        do throws(AccessibilityError) {
            return complete
                ? previous
                : try await root.access(priority: priority, startingAt: asked) { element throws(AccessibilityError) in
                    try read(element, previous: captured, recovering: recovering, childLimit: childLimit, offsets: offsets)
                }
        } catch where error.cause != .cancelled {
            var failed = previous
            failed.fields = previous.fields.map { recovering.contains($0.name) ? $0.failing(with: error) : $0 }
            failed.error = error
            return failed
        }
    }

    private func read(
        _ element: AXUIElement, previous: Sample?, recovering: Set<NSAccessibility.Attribute>, childLimit: Int, offsets: [NSAccessibility.Attribute: Int]
    ) throws(AccessibilityError) -> Sample {
        let decoding = makeDecoding(width: arrayLimit)
        let prior = (previous?.fields ?? []).keyed(by: \.name) { _, first, _ in first }
        func needsRead(_ name: NSAccessibility.Attribute) -> Bool { prior[name] == nil || recovering.contains(name) }
        let sampling = try element.sampled(
            protecting: request.element.excludingProtectedContent, decoding: decoding,
            reading: { opening throws(AccessibilityError) -> (AXUIElement.Attributes, (Projection, [NSAccessibility.Attribute], [NSAccessibility.Attribute]?)) in
                let advertised = projection == nil ? try element.attributeNames() : nil
                let projection = projection ?? selection(advertised ?? [])
                let (ordinary, paged) = projection.fields.lazy.filter(needsRead).partitioned { isCollection($0, offsets: offsets) || prior[$0]?.observation.projected?.list != nil }
                let probe = ordinary.allSatisfy(contentProtectionAttributes.contains) ? opening : nil
                let batch = probe ?? element.attributes(ordinary, recovery: recovery, required: Set(required).union(contentProtectionAttributes), decoding: decoding, advertised: advertised)
                return (try batch.answered(), (projection, paged, advertised))
            },
            extending: { batch, scope -> (content: (projection: Projection, answers: AXUIElement.Attributes, metadata: ElementMetadata, truncated: Bool), isExtended: Bool) in
                let (projection, paged, advertised) = scope
                let isIncluded = request.excludingRoles.isEmpty || batch.snapshotRole.map(request.excludingRoles.contains) == false
                let names = isIncluded ? paged + relationships.elements.filter(needsRead) : []
                let pages = names.map { name in
                    let link = relationships.contains(name)
                    let limit: Int? = link && request.scalarRelationships.contains(name) ? nil : (link ? childLimit : arrayLimit)
                    return element.observedField(name, offset: offsets[name, default: 0], limit: limit, decoding: decoding)
                }
                let answers = pages.isEmpty ? batch : AXUIElement.Attributes(answer: batch.answer, fields: batch.fields + pages)
                let (metadata, truncated) =
                    isIncluded && request.element.requestsMetadata
                    ? element.snapshotMetadata(for: request.element, from: answers, limit: arrayLimit, advertised: advertised, excluding: request.excludingAttributes)
                    : (metadata: ElementMetadata(), truncated: false)
                return (content: (projection, answers, metadata, truncated), isExtended: !pages.isEmpty || metadata != ElementMetadata())
            })
        switch sampling {
        case .withheld(let evidence):
            let claim = Result(catching: evidence.isProtected)
            return Sample(fields: Result(catching: evidence.answered).success?.protectionFields ?? [], error: claim.failure, protection: claim)
        case .disclosed(let batch, let confirmation, let content):
            let projection = content.projection
            func observed(_ name: NSAccessibility.Attribute) -> ElementSnapshot<AXElementHandle>.Field? { confirmation?[name] ?? content.answers[name] }
            let retained = prior.compactMapKeyedValues { name, field -> ElementSnapshot<AXElementHandle>.Field? in
                recovering.contains(name) ? observed(name).flatMap(field.retainingPrefix(after:)) : field
            }
            let pageError = content.answers.fields.dropFirst(batch.fields.count).firstNonNil { page in
                [page.error, page.countError].lazy.compactMap(\.self).first { !$0.isAbsent || retained[page.name] != nil }
            }
            let sampled = ElementSnapshot.protection(in: (confirmation ?? batch).fields) ?? previous?.protection
            return Sample(
                fields: projection.occurrences.compactMap { name in retained[name] ?? observed(name) }, metadata: content.metadata, source: previous?.source == .bulk ? .recovered : .element,
                error: pageError, hasOmittedAttributes: projection.truncated, hasOmittedDetails: content.truncated || previous?.hasOmittedDetails == true,
                stringTruncationRequested: previous?.stringTruncationRequested.intersection(retained.keys) ?? [], protection: previous?.protection == .success(true) ? .success(true) : sampled)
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

    private var bulkProjection: Projection? {
        let isPlain = request.element == ElementSnapshotRequest(attributes: request.element.attributes, retryingOmissions: request.element.retryingOmissions)
        let asked = relationships.union(required).union(request.element.attributes ?? [])
        let isPaged = request.arrayOffsets.contains { name, offset in offset > 0 && asked.contains(name) && isCollection(name, offsets: request.arrayOffsets) }
        let expandsScalars = depth > 0 && request.bounds.nodes > 1 && !request.scalarRelationships.isDisjoint(with: relationships)
        return isPlain && !isPaged && !expandsScalars && request.excludingRoles.isEmpty && ax_ui_element_hierarchy_is_available() ? projection : nil
    }

    func bulk(from root: Element) async throws(AccessibilityError) -> [AXElementHandle: Sample]? {
        switch request.mode {
        case .bulk(let isRequired, let returnsErrors, let truncatesStrings) where request.bounds.nodes > 0:
            let asked = root.client.currentInstant()
            do throws(AccessibilityError) {
                let projection = try bulkProjection.required(or: .unsupported)
                let capacity = try maximumBulkNodes.required(or: .unsupported)
                return try await root.access(priority: priority, startingAt: asked) { element throws(AccessibilityError) in
                    try copy(element, projection, capacity: capacity, returningErrors: returnsErrors, truncatingStrings: truncatesStrings)
                }
            } catch where error.cause == .system(.timedOut) && root.expires(with: deadline, startingAt: asked) && isExpired(at: root.client.currentInstant()) { return nil } catch
                where !isRequired && (error.isUnsupportedWrite || error.cause == .malformed)
            { return nil }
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
            try AccessibilityError.require((request.timeout ?? .zero) >= .zero, .init(.illegalArgument))
            let reader = HierarchyReader(request, priority: priority, protecting: request.element.excludingProtectedContent || allowing != nil || expanding != nil, startingAt: start)
            return try await ProcessRequests.withDeadline(reader.deadline) { () async throws(AccessibilityError) in
                let allowed = !reader.isExpired(at: client.currentInstant()) && allowing?(self) != false
                let bulk = allowed && !reader.isExpired(at: client.currentInstant()) ? try await reader.bulk(from: self) : nil
                let cuts: OrderedSet<TraversalLimit> = reader.isExpired(at: client.currentInstant()) ? [.deadline] : allowed ? [] : [.unavailable]
                let traversal = try await Traversal<Self, Hierarchy<Self>.Node>(
                    from: allowed ? [self] : [], levels: reader.depth, offset: 0, limit: .max, budget: request.bounds.nodes, cuts: cuts, includingRoot: true
                ).completed(maxConcurrent: client.policy.maxConcurrentRequests) { visits async throws(AccessibilityError) in
                    try client.requireOpen()
                    return try await visits.concurrentMap(maxConcurrent: visits.count) { visit async throws(AccessibilityError) in
                        try await reader.reading(visit, bulk: bulk, allowing: allowing, expanding: expanding)
                    }
                }
                let nodes = Array(traversal.matches)
                var limits = OrderedSet(traversal.limits).union(nodes.lazy.flatMap(\.limits))
                try client.requireOpen()
                limits.formUnion(reader.isExpired(at: client.currentInstant()) ? [.deadline] : [])
                return Hierarchy(root: self, nodes: nodes, visited: traversal.visited, limits: limits.elements)
            }
        } catch { throw error.located(file: file, line: line) }
    }
}

extension ElementSnapshot.Field where Reference == AXElementHandle {
    fileprivate func retainingPrefix(after page: Self) -> Self? {
        let failure = page.error ?? page.observation.failure
        let size = observation.projected?.list?.count ?? 0
        let lost = (page.observation.projected?.list?.count ?? 0) < min(size, page.count ?? size)
        return size > 0 && (failure != nil || lost)
            ? .init(
                name: name, observation: observation, count: count, offset: offset, error: failure ?? page.countError ?? .incomplete(.array), countError: page.countError, truncated: truncated,
                referenceErrors: referenceErrors) : nil
    }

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
            case .value(.list(let items)) where relationship && name != .sections: items.firstNonNil { $0.reference.failure }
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
