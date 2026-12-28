internal import Algorithms
public import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
internal import CasePathsCore
internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
internal import Encoding
internal import Foundation
internal import MacOSSPI
internal import MemberwiseInit
internal import OrderedCollections
internal import Processes
internal import Synchronization

// --- [VALUES] --------------------------------------------------------------------------

let contentProtectionAttributes: OrderedSet<NSAccessibility.Attribute> = [.subrole, .containsProtectedContent]

// --- [TYPES] ---------------------------------------------------------------------------

public struct Hierarchy<Reference: Hashable & Sendable>: Sendable {
    public enum Mode: Sendable {
        case perElement
        case preferBulk(returnAttributeErrors: Bool = true, truncateStrings: Bool = false)
        case requireBulk(returnAttributeErrors: Bool = true, truncateStrings: Bool = false)

        fileprivate var options: (required: Bool, errors: Bool, truncate: Bool)? {
            switch self {
            case .perElement: nil
            case .preferBulk(let errors, let truncate): (false, errors, truncate)
            case .requireBulk(let errors, let truncate): (true, errors, truncate)
            }
        }
    }

    @MemberwiseInit(.public) public struct Request: Sendable {
        public var attributes: [NSAccessibility.Attribute]? = [.role, .subrole, .containsProtectedContent, .identifier, .title, .description, .position, .size]
        public var requiredAttributes: [NSAccessibility.Attribute] = []
        public var relationships: [NSAccessibility.Attribute] = [.children]
        public var excludingAttributes: Set<NSAccessibility.Attribute> = []
        public var excludingRoles: Set<NSAccessibility.Role> = []
        public var maxDepth = 6
        public var maxNodes = 256
        public var maxAttributes = 32
        public var maxArrayCount = 32
        public var maxValueDepth: Int? = nil
        public var maxValueItems: Int? = nil
        public var maxBoundaryReferences = 0
        public var arrayOffsets: [NSAccessibility.Attribute: Int] = [:]
        public var scalarRelationships: Set<NSAccessibility.Attribute> = Element.Names.scalarRelationships
        public var timeout: Duration? = nil
        public var excludingProtectedContent = false
        public var includeActions = false
        public var includeActionDescriptions = false
        public var includeParameterizedAttributes = false
        public var retryingOmissions = false
        public var omissionRetryLimit = 8
        public var mode: Mode = .perElement
    }

    public enum Source: String, Codable, Sendable { case element, bulk, recovered }

    public struct Edge: Sendable {
        public let attribute: NSAccessibility.Attribute
        public let references: [Reference?]
        public let count: Int?
        public let offset: Int

        init(attribute: NSAccessibility.Attribute, elements: [Reference?], count: Int?, offset: Int = 0) {
            (self.attribute, references, self.count, self.offset) = (attribute, elements, count, offset)
        }

        public var elements: [Reference] { references.compactMap(\.self) }
    }

    public struct Node: Identifiable, Sendable {
        public let id: Reference
        public let depth: Int
        public let source: Source
        public let fields: [ElementSnapshot<Reference>.Field]
        public let edges: [Edge]
        public let actionNames: Result<[NSAccessibility.Action], AccessibilityError>?
        public let parameterizedAttributeNames: Result<[NSAccessibility.ParameterizedAttribute], AccessibilityError>?
        public let error: AccessibilityError?
        public let limits: [TraversalLimit]
        public internal(set) var stringTruncationRequested: Set<NSAccessibility.Attribute> = []
        public internal(set) var descriptionResults: [NSAccessibility.Action: Result<String?, AccessibilityError>] = [:]
        public internal(set) var referenceFailures: [Int: [AccessibilityError]] = [:]

        public var snapshot: ElementSnapshot<Reference> {
            .init(id: id, observations: fields, metadata: .init(actions: actionNames, descriptions: descriptionResults), referenceFailures: referenceFailures)
        }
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

    public subscript(_ reference: Reference) -> Node? { positions[reference].map { nodes[$0] } }
    public var rootNode: Node? { self[root] }
}

private struct HierarchyReader: Sendable {
    struct Sample: Sendable {
        let fields: [ElementSnapshot<AXElementHandle>.Field]
        var actionNames: Result<[NSAccessibility.Action], AccessibilityError>?
        var descriptionResults: [NSAccessibility.Action: Result<String?, AccessibilityError>] = [:]
        var parameterizedAttributeNames: Result<[NSAccessibility.ParameterizedAttribute], AccessibilityError>?
        var source: Hierarchy<Element>.Source = .element
        var error: AccessibilityError?
        var hasOmittedAttributes = false
        var hasOmittedDetails = false
        var stringTruncationRequested: Set<NSAccessibility.Attribute> = []
    }

    private final class OmissionRetries: Sendable {
        private let remaining = Mutex<[NSAccessibility.Attribute: Int?]>([:])
        private let limit: Int

        init(limit: Int) { self.limit = max(0, limit) }

        func hasAttempts(for name: NSAccessibility.Attribute) -> Bool { remaining.withLock { $0[name, default: limit] != 0 } }

        func recover(
            _ name: NSAccessibility.Attribute, using read: () throws(AccessibilityError) -> AttributeObservation<AXElementHandle>
        ) throws(AccessibilityError) -> AttributeObservation<AXElementHandle>? {
            let attempts = remaining.withLock { ledger in
                let available = ledger[name, default: limit]
                ledger.updateValue(available.map { max(0, $0 - 1) }, forKey: name)
                return available
            }
            let reply: AttributeObservation<AXElementHandle>? =
                switch attempts {
                case 0?: nil
                default: try read()
                }
            switch reply {
            case .value(.refused), .value(.malformed), .value(.truncated), .value(.unresolved), .refused, .unanswered, .malformed: return reply
            case .value:
                remaining.withLock { $0[name, default: limit] = nil }
                return reply
            default: return nil
            }
        }
    }

    private let request: Hierarchy<Element>.Request
    private let priority: AccessibilityClient.Priority
    private let deadline: ContinuousClock.Instant?
    let depth: Int
    private let arrayLimit: Int
    private let required: OrderedSet<NSAccessibility.Attribute>
    private let relationships: OrderedSet<NSAccessibility.Attribute>
    private let traversed: OrderedSet<NSAccessibility.Attribute>
    private let protectionAttributes: OrderedSet<NSAccessibility.Attribute>
    private let omissionRetries: OmissionRetries

    init(_ request: Hierarchy<Element>.Request, priority: AccessibilityClient.Priority, protecting: Bool) {
        (self.request, self.priority) = (request, priority)
        omissionRetries = OmissionRetries(limit: request.omissionRetryLimit)
        deadline = request.timeout.map { ContinuousClock.now.advanced(by: max(.zero, $0)) }
        (depth, arrayLimit) = (max(0, request.maxDepth), max(0, request.maxArrayCount))
        protectionAttributes = OrderedSet(contentProtectionAttributes.filter { _ in protecting })
        let probes = protectionAttributes.union([NSAccessibility.Attribute.role].filter { _ in !request.excludingRoles.isEmpty })
        required = OrderedSet(request.requiredAttributes).subtracting(request.excludingAttributes).union(probes)
        relationships = OrderedSet(request.relationships).subtracting(request.excludingAttributes).subtracting(probes)
        traversed =
            switch (depth, arrayLimit, request.maxNodes) {
            case (0, _, _), (_, 0, _), (_, _, ...1): []
            default: relationships.subtracting(request.scalarRelationships)
            }
    }

    private func decoding(width: Int) -> AttributeDecoding { .init(arrayLimit: width, depthLimit: request.maxValueDepth, itemLimit: request.maxValueItems) }

    private var maximumBulkNodes: Int? {
        let width = arrayLimit.multipliedReportingOverflow(by: traversed.count)
        return switch width.partialValue {
        case 0 where !width.overflow: 1
        case _ where width.overflow || depth >= request.maxNodes: nil
        case 1: depth + 1
        case let factor:
            sequence(first: (remaining: depth, nodes: 1)) { level in
                switch level.nodes {
                case let size where size <= (request.maxNodes - 1) / factor: (remaining: level.remaining - 1, nodes: 1 + level.nodes * factor)
                default: nil
                }
            }.first { $0.remaining == 0 }?.nodes
        }
    }

    private func selection(_ names: [NSAccessibility.Attribute]) -> (fields: [NSAccessibility.Attribute], truncated: Bool) {
        let available = OrderedSet(names).subtracting(request.excludingAttributes).subtracting(relationships).subtracting(required)
        let selected = available.prefix(max(0, request.maxAttributes))
        return (required.subtracting(relationships).elements + selected, selected.count < available.count)
    }

    private func remainingTime() throws(AccessibilityError) -> Duration? {
        try AccessibilityError.checkCancellation()
        return switch deadline.map({ ContinuousClock.now.duration(to: $0) }) {
        case let remaining? where remaining <= .zero: throw .unanswered
        case let remaining: remaining
        }
    }

    // --- [TRAVERSAL]

    func reading(
        _ visit: Traversal<Element, Hierarchy<Element>.Node>.Visit, bulk: [AXElementHandle: Sample]?, allowing: (@Sendable (Element) -> Bool)?,
        expanding: (@Sendable (Hierarchy<Element>.Node) -> Bool)?
    ) async throws(AccessibilityError) -> Traversal<Element, Hierarchy<Element>.Node>.Reading? {
        let root = visit.node
        let captured = bulk.map { $0[AXElementHandle(root.rawValue)] ?? Sample(fields: [], source: .bulk, error: .absent) }
        let childLimit = min(arrayLimit, max(visit.childLimit ?? 0, request.maxBoundaryReferences))
        let offsets =
            switch visit.depth {
            case 0: request.arrayOffsets
            default: [NSAccessibility.Attribute: Int]()
            }
        let read = try await sample(root, captured: captured, childLimit: childLimit, offsets: offsets)
        try root.client.requireOpen()
        switch read.error?.cause {
        case .cancelled?: throw .cancelled
        default: break
        }
        switch (request.excludingRoles.isEmpty, read.fields.first(where: { $0.name == .role })?.observation.projected?.text) {
        case (false, nil), (false, ""?): return nil
        case (false, let role?) where request.excludingRoles.contains(.init(rawValue: role)): return .init()
        default: break
        }
        let visible = read.fields.filter { !request.excludingAttributes.contains($0.name) || protectionAttributes.contains($0.name) }.map { field in
            switch field.name {
            case let name where relationships.contains(name): field.limited(to: childLimit, scalar: request.scalarRelationships.contains(name))
            default: field
            }
        }
        let handles = visible.map { $0.observation.projected?.references ?? [] }
        let references = OrderedSet(handles.joined())
        let bindings = root.bindings(for: references)
        let accepted = bindings.compactMapValues { $0[case: \.success] }.filter { allowing?($0.value) != false }
        let failures = Dictionary(
            uniqueKeysWithValues: handles.enumerated().compactMap { index, members -> (Int, [AccessibilityError])? in
                let errors = members.compactMap { bindings[$0]?[case: \.failure] }
                return errors.first.map { _ in (index, errors) }
            })
        let fields = visible.map { field in field.projecting(field.observation.resolving { accepted[$0] }) }
        let edges = fields.filter { relationships.contains($0.name) }.map { field -> Hierarchy<Element>.Edge in
            let elements: [Element?] =
                switch field.observation {
                case .value(.element(let target)): [target]
                case .value(.unresolved): [nil]
                case .value(.list(let items)) where field.name == .sections: items.map { $0.section?.object }
                case .value(.list(let items)): items.map(\.element)
                default: []
                }
            return .init(attribute: field.name, elements: elements, count: field.count, offset: field.offset)
        }
        let fieldError = visible.firstNonNil { $0.failure(process: root.process?.pid, relationship: relationships.contains($0.name), childLimit: childLimit) }
        let error = read.error ?? fieldError ?? references.firstNonNil { bindings[$0]?[case: \.failure] }
        let truncated = fields.contains { ($0.count ?? 0) - $0.offset > arrayLimit }
        let limits: OrderedDictionary<TraversalLimit, Bool> = [.attributes: read.hasOmittedAttributes, .array: truncated || read.hasOmittedDetails, .deadline: deadline.map { $0 <= .now } == true]
        let node = Hierarchy<Element>.Node(
            id: root, depth: visit.depth, source: read.source, fields: fields, edges: edges, actionNames: read.actionNames, parameterizedAttributeNames: read.parameterizedAttributeNames, error: error,
            limits: limits.elements.filter(\.value).map(\.key), stringTruncationRequested: read.stringTruncationRequested.intersection(fields.map(\.name)), descriptionResults: read.descriptionResults,
            referenceFailures: failures)
        let successors = edges.flatMap(\.elements).filter { $0 != root }
        let expand = expanding?(node) != false
        let complete =
            error == nil && accepted.count == references.count && read.actionNames?[case: \.failure] == nil && read.parameterizedAttributeNames?[case: \.failure] == nil
            && !read.descriptionResults.values.contains { $0[case: \.failure] != nil }
            && fields.allSatisfy { field in field.isComplete(arrayLimit: arrayLimit, childLimit: childLimit, relationships: relationships) }
        let omitted =
            childLimit < arrayLimit
            && read.fields.contains { field in relationships.contains(field.name) && (field.count.map { $0 - field.offset } ?? field.observation.projected?.list?.count ?? 0) > childLimit }
        let cut = expand && (omitted || visit.depth == depth && !successors.isEmpty)
        return .init(children: successors.filter { _ in expand && visit.depth < depth }, isTruncated: cut, match: node, isComplete: complete)
    }

    private func access<Value: Sendable>(_ root: Element, _ operation: @escaping @Sendable (AXUIElement) throws(AccessibilityError) -> Value) async throws(AccessibilityError) -> Value {
        try await root.access(priority: priority, timeout: remainingTime()) { element throws(AccessibilityError) in
            _ = try remainingTime()
            return try operation(element)
        }
    }

    // --- [ELEMENTS]

    private func sample(_ root: Element, captured: Sample?, childLimit: Int, offsets: [NSAccessibility.Attribute: Int]) async throws(AccessibilityError) -> Sample {
        let previous = captured ?? Sample(fields: [])
        let missing = Set(
            previous.fields.filter { field in
                let limit =
                    switch field.name {
                    case _ where relationships.contains(field.name): childLimit
                    default: arrayLimit
                    }
                switch field.observation {
                case .missing: return field.count == nil || limit > 0
                case .value(.list(let items)): return field.count.map { items.count < min($0 - field.offset, limit) } == true
                default: return field.observation.isOmitted && (required.contains(field.name) || contentProtectionAttributes.contains(field.name) || request.retryingOmissions)
                }
            }.map(\.name))
        switch captured {
        case let row? where request.mode.options?.required == true || row.error != .absent && row.error != .missing && missing.isEmpty: return row
        default: break
        }
        let recovering =
            switch (captured?.error, missing.isEmpty) {
            case (.missing?, true): Set(previous.fields.map(\.name))
            default: missing
            }
        do throws(AccessibilityError) {
            return try await access(root) { element throws(AccessibilityError) in try read(element, previous: captured, recovering: recovering, childLimit: childLimit, offsets: offsets) }
        } catch where error.cause != .cancelled {
            var result = previous
            result.error = error
            return result
        }
    }

    private func probe(_ element: AXUIElement, decoding: AttributeDecoding) throws(AccessibilityError) -> AXUIElement.Attributes? {
        switch protectionAttributes.isEmpty {
        case true: nil
        case false:
            try ProcessRequests.sample(until: deadline) { () throws(AccessibilityError) in
                element.attributes(protectionAttributes.elements, required: Set(protectionAttributes), until: deadline, decoding: decoding)
            }
        }
    }

    private func withheld(_ batch: AXUIElement.Attributes?) throws(AccessibilityError) -> Sample? {
        switch batch {
        case let batch? where !protectionAttributes.isEmpty:
            switch Result(catching: batch.isProtected) {
            case .success(false): nil
            case .success(true): Sample(fields: batch.protectionFields)
            case .failure(let error) where error.cause == .cancelled: throw error
            case .failure(let error): Sample(fields: batch.protectionFields, error: error)
            }
        default: nil
        }
    }

    private func read(
        _ element: AXUIElement, previous: Sample?, recovering: Set<NSAccessibility.Attribute>, childLimit: Int, offsets: [NSAccessibility.Attribute: Int]
    ) throws(AccessibilityError) -> Sample {
        let decoding = self.decoding(width: arrayLimit)
        let initial = try probe(element, decoding: decoding)
        switch try withheld(initial) {
        case let evidence?: return evidence
        case nil: break
        }
        let discovered =
            switch request.attributes {
            case let names?: names
            case nil: try element.attributeNames(until: deadline)
            }
        let projection = selection(discovered)
        let prior = Dictionary(uniqueKeysWithValues: (previous?.fields ?? []).map { ($0.name, $0) })
        func needsRead(_ name: NSAccessibility.Attribute) -> Bool { prior[name] == nil || recovering.contains(name) }
        let (ordinary, paged) = projection.fields.filter(needsRead).partitioned { isCollection($0, offsets: offsets) || prior[$0]?.observation.projected?.list != nil }
        let demanded = Set(required).union(contentProtectionAttributes)
        let batch =
            switch initial {
            case let probe? where ordinary.allSatisfy(protectionAttributes.contains): probe
            default: try ProcessRequests.sample(until: deadline) { () throws(AccessibilityError) in element.attributes(ordinary, required: demanded, until: deadline, decoding: decoding) }
            }
        switch try withheld(batch) {
        case let evidence?: return evidence
        case nil: break
        }
        let answer = Result(catching: batch.answered)
        let omitted = batch.ordered.filter { request.retryingOmissions && $0.observation.isOmitted && !demanded.contains($0.name) && omissionRetries.hasAttempts(for: $0.name) }.map(\.name)
        let recovery = Result { () throws(AccessibilityError) in try recoverOmissions(omitted, on: element, discovered: discovered, decoding: decoding) }
        let recovered: (values: [NSAccessibility.Attribute: AttributeObservation<AXElementHandle>], error: AccessibilityError?) =
            switch recovery {
            case .success(let reply): reply
            case .failure(let error): ([:], error)
            }
        let included = request.excludingRoles.isEmpty || batch.snapshotRole.map(request.excludingRoles.contains) == false
        let pages = (paged + relationships.elements).filter { included && needsRead($0) }.map { name in
            let limit: Int? =
                switch name {
                case _ where !relationships.contains(name): arrayLimit
                case _ where request.scalarRelationships.contains(name): nil
                default: childLimit
                }
            return element.observedField(name, offset: offsets[name, default: 0], limit: limit, until: deadline, decoding: decoding)
        }
        let actions = detail(included && (request.includeActions || request.includeActionDescriptions)) { () throws(AccessibilityError) in try OrderedSet(element.actions(until: deadline)) }
        let offered = actions?.map { Array($0.prefix(arrayLimit)) }
        let descriptions =
            switch request.includeActionDescriptions {
            case true: element.actionDescriptions(for: offered?[case: \.success] ?? [], until: deadline)
            case false: [NSAccessibility.Action: Result<String?, AccessibilityError>]()
            }
        let parameters = detail(included && request.includeParameterizedAttributes) { () throws(AccessibilityError) in
            try element.parameterizedAttributes(until: deadline).sorted { left, right in left.rawValue < right.rawValue }
        }
        let retryingContent = !omitted.isEmpty || ordinary.contains { demanded.contains($0) && !protectionAttributes.contains($0) }
        let final: AXUIElement.Attributes? =
            switch (pages.isEmpty, retryingContent, actions, parameters) {
            case (true, false, nil, nil): nil
            default: try probe(element, decoding: decoding)
            }
        switch try withheld(final) {
        case let evidence?: return evidence
        case nil: break
        }
        let fetched = Dictionary(uniqueKeysWithValues: pages.map { ($0.name, $0) })
        let process = element.process
        func observed(_ name: NSAccessibility.Attribute) -> ElementSnapshot<AXElementHandle>.Field? {
            let observation = final?.observations[name] ?? recovered.values[name] ?? batch.observations[name]
            let error = final?.slotErrors[name] ?? batch.slotErrors[name]
            return fetched[name] ?? observation.map { .init(name: name, observation: $0, count: decoding.counts[name], error: error) }
        }
        let retained = prior.filter { name, field in
            !recovering.contains(name) || observed(name)?.failure(process: process, relationship: relationships.contains(name), childLimit: childLimit) != nil
                && field.observation.projected != nil
        }
        let fields = (projection.fields + relationships.elements).compactMap { name in
            retained[name] ?? observed(name)
        }
        let source: Hierarchy<Element>.Source =
            switch previous?.source {
            case .bulk?: .recovered
            default: .element
            }
        let overflow = max(parameters?[case: \.success]?.count ?? 0, actions?[case: \.success]?.count ?? 0) > arrayLimit
        let pageError: AccessibilityError? = pages.firstNonNil { page in
            switch page.error ?? page.countError {
            case let error? where !error.isAbsent || retained[page.name] != nil: error
            default: nil
            }
        }
        let retainedError: AccessibilityError? = projection.fields.firstNonNil { name in
            switch retained[name] {
            case .some where recovering.contains(name): observed(name)?.failure(process: process, relationship: relationships.contains(name), childLimit: childLimit)
            default: nil
            }
        }
        let error = answer[case: \.failure] ?? recovered.error ?? pageError ?? retainedError
        return Sample(
            fields: fields, actionNames: offered, descriptionResults: descriptions, parameterizedAttributeNames: parameters?.map { Array($0.prefix(arrayLimit)) }, source: source, error: error,
            hasOmittedAttributes: projection.truncated, hasOmittedDetails: overflow || decoding.truncated || previous?.hasOmittedDetails == true,
            stringTruncationRequested: previous?.stringTruncationRequested.intersection(retained.keys) ?? [])
    }

    private func recoverOmissions(
        _ omitted: [NSAccessibility.Attribute], on element: AXUIElement, discovered: [NSAccessibility.Attribute], decoding: AttributeDecoding
    ) throws(AccessibilityError) -> (values: [NSAccessibility.Attribute: AttributeObservation<AXElementHandle>], error: AccessibilityError?) {
        let advertised: Set<NSAccessibility.Attribute> =
            switch (omitted.first, request.attributes) {
            case (nil, _): []
            case (.some, nil): Set(discovered)
            case (.some, .some): try Set(element.attributeNames(until: deadline))
            }
        let replies = omitted.filter(advertised.contains).map { name in
            Result { () throws(AccessibilityError) in
                try omissionRetries.recover(name) { () throws(AccessibilityError) in try element.observeAttribute(name, until: deadline, decoding: decoding) }.map { (name, $0) }
            }
        }
        let values = replies.compactMap { try? $0.get() }
        let failure: AccessibilityError? = replies.firstNonNil { reply in
            switch reply {
            case .success: nil
            case .failure(let error): error
            }
        }
        return (Dictionary(uniqueKeysWithValues: values), failure)
    }

    private func detail<Value>(_ requested: Bool, _ read: () throws(AccessibilityError) -> Value) -> Result<Value, AccessibilityError>? {
        switch requested {
        case false: nil
        case true: Result { () throws(AccessibilityError) in try ProcessRequests.sample(until: deadline, read) }
        }
    }

    // --- [COLLECTIONS]

    private func isCollection(_ name: NSAccessibility.Attribute, offsets: [NSAccessibility.Attribute: Int]) -> Bool {
        switch name {
        case .role: false
        case _ where contentProtectionAttributes.contains(name): false
        case _ where relationships.contains(name): !request.scalarRelationships.contains(name)
        default: AXUIElement.isCollection(name) || offsets[name] != nil
        }
    }

    // --- [BULK_READS]

    func bulk(from root: Element?, scoped: Bool) async throws(AccessibilityError) -> [AXElementHandle: Sample]? {
        let details = request.includeActions || request.includeActionDescriptions || request.includeParameterizedAttributes
        do throws(AccessibilityError) {
            switch (root, request.mode.options, request.attributes, maximumBulkNodes) {
            case (nil, _, _, _), (_, nil, _, _): return nil
            case _ where request.maxNodes <= 0: return nil
            case (let root?, let settings?, let names?, let bound?) where !scoped && !details && request.excludingRoles.isEmpty && ax_ui_element_hierarchy_is_available():
                let projection = selection(names)
                let attributes = projection.fields + relationships.elements
                switch attributes.first(where: { request.arrayOffsets[$0, default: 0] > 0 && isCollection($0, offsets: request.arrayOffsets) }) {
                case .some: throw .unsupported
                case nil:
                    return try await access(root) { element throws(AccessibilityError) in
                        try copy(element, attributes: attributes, omitted: projection.truncated, bound: bound, errors: settings.errors, truncate: settings.truncate)
                    }
                }
            default: throw .unsupported
            }
        } catch where request.mode.options?.required == false {
            return switch error.cause {
            case .unsupported, .absent, .malformed, .accessibility: nil
            default: throw error
            }
        }
    }

    private func copy(_ element: AXUIElement, attributes: [NSAccessibility.Attribute], omitted: Bool, bound: Int, errors: Bool, truncate: Bool) throws(AccessibilityError) -> [AXElementHandle: Sample]
    {
        let (levels, width) =
            switch (traversed.first, attributes.count) {
            case (nil, relationships.count): (0, min(arrayLimit, max(0, request.maxBoundaryReferences)))
            case (nil, _): (0, arrayLimit)
            case (.some, _): (depth, arrayLimit)
            }
        let options: [CFString: Any] = [
            kAXUIElementCopyHierarchyArrayAttributesKey: traversed.map(\.rawValue),
            kAXUIElementCopyHierarchySkipInspectionForAttributesKey: attributes.filter { !traversed.contains($0) }.map(\.rawValue), kAXUIElementCopyHierarchyMaxArrayCountKey: width,
            kAXUIElementCopyHierarchyMaxDepthKey: levels, kAXUIElementCopyHierarchyReturnAttributeErrorsKey: errors, kAXUIElementCopyHierarchyTruncateStringsKey: truncate
        ]
        let (status, result) = try element.readOutcome(CFTypeRef?.none, until: deadline) { output in
            unsafe _AXUIElementCopyHierarchy(element, attributes.map(\.rawValue) as CFArray, options as CFDictionary, &output)
        }
        let rows: NSDictionary =
            switch (status, result as? NSDictionary) {
            case (.success, let rows?) where rows.count <= bound: rows
            case (.success, _): throw .malformed
            case (let failure, _): throw AccessibilityError(failure, process: element.process)
            }
        return Dictionary(
            try rows.map { key, value throws(AccessibilityError) -> (AXElementHandle, Sample) in
                let raw = try AXUIElement.decode(key as CFTypeRef).required()
                let row = value as? NSDictionary
                let marker = row?[kAXUIElementCopyHierarchyIncompleteResultKey] as? NSNumber
                let incomplete = marker.map { CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue } == true
                let sample: Sample
                switch row {
                case nil: sample = Sample(fields: [], source: .bulk, error: .malformed)
                case let fields?:
                    let decoding = decoding(width: width)
                    let offsets =
                        switch raw {
                        case element: request.arrayOffsets
                        default: [NSAccessibility.Attribute: Int]()
                        }
                    let values = attributes.map { decode(fields[$0.rawValue], as: $0, offsets: offsets, decoding: decoding) }
                    let truncating = values.filter { field in
                        switch field.observation {
                        case .value(.text), .value(.attributedText), .value(.record), .value(.list): truncate
                        default: false
                        }
                    }
                    sample = Sample(
                        fields: values, source: .bulk, error: incomplete ? .missing : nil, hasOmittedAttributes: omitted,
                        hasOmittedDetails: decoding.truncated, stringTruncationRequested: Set(truncating.map(\.name)))
                }
                return (AXElementHandle(raw), sample)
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
        let code: OpenEnum<AXError>? =
            switch error {
            case let number as NSNumber where CFGetTypeID(number) == CFNumberGetTypeID(): Int32(exactly: number).map(OpenEnum<AXError>.init(rawValue:))
            default: nil
            }
        let observation: AttributeObservation<AXElementHandle> =
            switch (error, code, record?[kAXUIElementCopyHierarchyResultValueKey]) {
            case _ where wrapper == nil: .missing
            case _ where record == nil || reported != nil && count == nil: .malformed
            case (.some, _, .some), (_, .known(.success)?, _): .malformed
            case (_, .known(let status)?, _): .init(answer: status, raw: nil)
            case (_, .unknown(let raw)?, _): .value(.refused(error: .unknown(raw)))
            case (.some, _, _): .malformed
            case (nil, _, let value?)
            where CFGetTypeID(value as CFTypeRef) == CFArrayGetTypeID() && CFArrayGetCount(unsafe unsafeDowncast(value as CFTypeRef, to: CFArray.self)) > min(decoding.arrayLimit, count ?? .max):
                .malformed
            case (nil, _, let value?): .init(answer: .success, raw: value as CFTypeRef, for: name, decoding: decoding)
            case (nil, _, nil) where scalar != true && (count == 0 || count != nil && decoding.arrayLimit == 0): .value(.list(values: []))
            case (nil, _, nil): .missing
            }
        return ElementSnapshot<AXElementHandle>.Field(name: name, observation: observation, count: count).limited(to: decoding.arrayLimit, scalar: scalar)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AXUIElement {
    package static func isCollection(_ name: NSAccessibility.Attribute) -> Bool { Element.Names.arrayAttributes.contains(name) }

    package func observedField(
        _ name: NSAccessibility.Attribute, offset: Int, limit: Int?, until deadline: ContinuousClock.Instant?, decoding: AttributeDecoding
    ) -> ElementSnapshot<AXElementHandle>.Field {
        let count = limit.map { _ in
            Result { () throws(AccessibilityError) in try ProcessRequests.sample(until: deadline) { () throws(AccessibilityError) in try attributeCount(name, until: deadline) } }
        }
        let total = count?[case: \.success]
        let countError = count?[case: \.failure]
        let start = limit.map { _ in min(max(0, offset), total ?? .max) } ?? 0
        let result = Result { () throws(AccessibilityError) -> AttributeObservation<AXElementHandle> in
            switch (limit, countError?.cause) {
            case (nil, _): return try observeAttribute(name, until: deadline, decoding: decoding)
            case (_, .accessibility(let status)?) where status.code == .noValue: throw countError ?? .absent
            case (let width?, let cause?) where width <= 0 && cause.isAbsent: throw cause
            case (_, .cancelled?), (_, .noSuchProcess?), (_, .notOpen?): throw countError ?? .notOpen
            case (let width?, _):
                let length = min(max(0, width), decoding.arrayLimit, (total ?? .max) - start)
                switch length {
                case 0: return .value(.list(values: []))
                case _ where !decoding.admitsContainer(at: 1): return .value(.truncated)
                default:
                    let items = try ProcessRequests.sample(until: deadline) { () throws(AccessibilityError) in
                        try attributeValues(name, in: start..<(start + length), until: deadline, decoding: decoding).required(or: .missing)
                    }
                    return .value(.list(values: items))
                }
            }
        }
        let observation: AttributeObservation<AXElementHandle> =
            switch result {
            case .success(let observed): observed
            case .failure(.accessibility(let status)): .init(answer: status.code, raw: nil)
            case .failure(.missing), .failure(.absent): .missing
            case .failure(.null): .null
            case .failure(.malformed): .malformed
            case .failure(.notOpen): .refused(.invalidUIElement)
            case .failure: .unanswered
            }
        let cardinality = total ?? observation.projected?.element.map { _ in 1 }
        return .init(name: name, observation: observation, count: cardinality, offset: start, error: result[case: \.failure], countError: countError)
    }
}

extension Element {
    public func hierarchy(
        _ request: Hierarchy<Self>.Request = .init(), priority: AccessibilityClient.Priority = .medium, allowing: (@Sendable (Self) -> Bool)? = nil,
        expanding: (@Sendable (Hierarchy<Self>.Node) -> Bool)? = nil, file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) -> Hierarchy<Self> {
        do throws(AccessibilityError) {
            try client.requireOpen()
            let starts = [self].filter(allowing ?? { _ in true })
            let initial: OrderedSet<TraversalLimit> =
                switch starts.first {
                case nil: [.unavailable]
                case .some: []
                }
            let scoped = request.excludingProtectedContent || allowing != nil || expanding != nil
            let reader = HierarchyReader(request, priority: priority, protecting: scoped)
            let bulk = try await reader.bulk(from: starts.first, scoped: scoped)
            let traversal = try await Traversal<Self, Hierarchy<Self>.Node>(from: starts, levels: reader.depth, offset: 0, limit: .max, budget: request.maxNodes, cuts: initial, includingRoot: true)
                .completed(maxConcurrent: client.policy.maxConcurrentRequests) { visits async throws(AccessibilityError) in
                    try client.requireOpen()
                    return try await visits.concurrentMap(maxConcurrent: visits.count) { visit async throws(AccessibilityError) in
                        try await reader.reading(visit, bulk: bulk, allowing: allowing, expanding: expanding)
                    }
                }
            let nodes: [Hierarchy<Self>.Node] = Array(traversal.matches)
            let limits = OrderedSet(traversal.limits).union(nodes.flatMap(\.limits))
            let hierarchy = Hierarchy(root: self, nodes: nodes, visited: traversal.visited, limits: limits.elements)
            try client.requireOpen()
            return hierarchy
        } catch { throw error.located(file: file, line: line) }
    }
}

extension ElementSnapshot.Field where Reference == AXElementHandle {
    fileprivate func limited(to limit: Int, scalar: Bool?) -> Self {
        switch observation {
        case .value(.truncated), .value(.unresolved), .value(.refused): self
        case .value(.element) where scalar == true && (count ?? 1) == 1 && limit == 0: .init(name: name, observation: .missing, count: 1, error: error, countError: countError)
        case .value(.element) where scalar == true && (count ?? 1) == 1: .init(name: name, observation: observation, count: 1, error: error, countError: countError)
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

    fileprivate func failure(process: pid_t?, relationship: Bool, childLimit: Int) -> AccessibilityError? {
        switch error {
        case let error? where !error.isAbsent: return error
        default: break
        }
        return switch observation {
        case .refused(let status) where !status.isAbsent || (count ?? 0) > offset: AccessibilityError(status, process: process)
        case .unanswered: .unanswered
        case .missing where !relationship || childLimit > 0 || count == nil: .missing
        case .null where (count ?? 0) > offset: .null
        case .value(.list(let items)) where relationship && name != .sections:
            items.first { $0.element == nil }.flatMap { item in Result { () throws(AccessibilityError) in try item.requiredElement(process: process) }[case: \.failure] }
        case .malformed, .value(.malformed): .malformed
        default: nil
        }
    }
}

extension ElementSnapshot.Field {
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

extension AttributeValue {
    fileprivate var isComplete: Bool {
        switch self {
        case .malformed, .refused, .unresolved, .truncated: false
        case .list(let values): values.allSatisfy(\.isComplete)
        case .record(let fields): fields.values.allSatisfy(\.isComplete)
        case .attributedText(let text): text.runs.allSatisfy { $0.attributes.values.allSatisfy(\.isComplete) }
        default: true
        }
    }
}
