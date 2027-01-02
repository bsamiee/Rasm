public import AccessibilityControl
internal import Algorithms
public import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
public import CasePaths
internal import Concurrency
public import CoreGraphics
internal import Desktop
public import Encoding
public import Foundation
internal import IdentifiedCollections
internal import MemberwiseInit
internal import OrderedCollections
internal import Processes
internal import Search
internal import System
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public enum InterfaceQuery: Decodable, Sendable {
    private enum CodingKeys: CodingKey {
        case root
        case candidates
        case matching
        case attributes
        case details
        case checkingSettable
        case offset
        case limit
        case maxArrayCount
        case arrayOffsets
        case inspection
        case parameterized
    }

    case select(Selection)
    case inspect(root: Root, inspection: Inspection)
    case parameterized(root: Root, attribute: Parameterized)

    public static let defaultAttributes: [NSAccessibility.Attribute] = [.role, .identifier, .title]
    public static let defaultLimit = 32

    public init(
        root: Root = .application, candidates: Candidates? = nil, matching criteria: Criteria = Criteria(), attributes: [NSAccessibility.Attribute] = defaultAttributes,
        details: Set<ElementSnapshotRequest.Detail> = [], checkingSettable: [NSAccessibility.Attribute] = [], offset: Int = 0, limit: Int = defaultLimit, maxArrayCount: Int? = nil,
        arrayOffsets: [NSAccessibility.Attribute: Int] = [:]
    ) {
        let implied: Candidates =
            switch root {
            case .application, .window: .descendants()
            case .focused, .point, .element: .root
            }
        self = .select(
            .init(
                root: root, candidates: candidates ?? implied, criteria: criteria, attributes: attributes, details: details, checkingSettable: checkingSettable, offset: offset, limit: limit,
                maxArrayCount: maxArrayCount, arrayOffsets: arrayOffsets))
    }

    public init(root: Root = .application, inspection: Inspection) { self = .inspect(root: root, inspection: inspection) }

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let root = try fields.decode(forKey: .root, as: Root.self, default: .application)
        let inspection = try fields.decodeIfPresent(Inspection.self, forKey: .inspection)
        let parameterized = try fields.decodeIfPresent(Parameterized.self, forKey: .parameterized)
        self =
            switch (inspection, parameterized) {
            case (let inspection?, nil) where fields.allKeys.allSatisfy({ $0 == .root || $0 == .inspection }): .inspect(root: root, inspection: inspection)
            case (nil, let attribute?) where fields.allKeys.allSatisfy({ $0 == .root || $0 == .parameterized }): .parameterized(root: root, attribute: attribute)
            case (.some, _): throw DecodingError.dataCorruptedError(forKey: .inspection, in: fields, debugDescription: "Inspection accepts only a root and inspection options")
            case (_, .some): throw DecodingError.dataCorruptedError(forKey: .parameterized, in: fields, debugDescription: "A parameterized read accepts only a root and one attribute")
            case (nil, nil):
                try Self(
                    root: root, candidates: fields.decode(forKey: .candidates), matching: fields.decode(forKey: .matching, as: Criteria.self, default: Criteria()),
                    attributes: fields.decodeIfPresent([String].self, forKey: .attributes)?.map(NSAccessibility.Attribute.init(rawValue:)) ?? Self.defaultAttributes,
                    details: fields.decode(forKey: .details, as: Set<ElementSnapshotRequest.Detail>.self, default: []),
                    checkingSettable: fields.decode(forKey: .checkingSettable, as: [String].self, default: []).map(NSAccessibility.Attribute.init(rawValue:)),
                    offset: fields.decode(forKey: .offset, as: Int.self, default: 0), limit: fields.decode(forKey: .limit, as: Int.self, default: Self.defaultLimit),
                    maxArrayCount: fields.decode(forKey: .maxArrayCount),
                    arrayOffsets: fields.decode(forKey: .arrayOffsets, as: [String: Int].self, default: [:]).keyed(as: NSAccessibility.Attribute.init(rawValue:)))
            }
    }
}

extension InterfaceQuery {
    @TaggedDecodable public enum Root: Sendable {
        case application
        case window(id: CGWindowID)
        case focused
        case point(at: CGPoint, window: CGWindowID? = nil)
        case element(ref: ElementReference)
    }

    @TaggedDecodable public enum Candidates: Sendable {
        public enum Direction: String, Decodable, Sendable { case next, previous }

        case root
        case children
        case descendants(depth: Int? = nil, order: TraversalOrder = .breadthFirst)

        case search(
            keys: [NSAccessibilitySearchKey] = [], visibleOnly: Bool? = nil, direction: Direction = .next, start: ElementReference? = nil, text: String? = nil, immediateDescendantsOnly: Bool? = nil)
    }

    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Criteria: Decodable, Sendable {
        private enum CodingKeys: CodingKey {
            case role
            case subrole
            case identifier
            case label
            case value
            case attributes
        }

        private static let searchKeys: [NSAccessibility.Role: [NSAccessibilitySearchKey]] = [
            .button: [.buttonSearchKey, .controlSearchKey], .popUpButton: [.buttonSearchKey, .controlSearchKey], .checkBox: [.checkBoxSearchKey, .buttonSearchKey, .controlSearchKey],
            .colorWell: [.controlSearchKey], .incrementor: [.controlSearchKey], .slider: [.controlSearchKey], .headingRole: [.headingSearchKey], .link: [.linkSearchKey],
            .outline: [.outlineSearchKey, .controlSearchKey], .radioGroup: [.radioGroupSearchKey], .table: [.tableSearchKey, .controlSearchKey], .textArea: [.textFieldSearchKey, .controlSearchKey],
            .textField: [.textFieldSearchKey, .controlSearchKey]
        ]

        public var role: NSAccessibility.Role?
        public var subrole: NSAccessibility.Subrole?
        public var identifier: String?
        public var label: String?
        public var value: AttributeScalar?
        public var attributes: [NSAccessibility.Attribute: AttributeScalar] = [:]

        public init(from decoder: any Decoder) throws(any Error) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            self = try Self(
                role: fields.decodeIfPresent(String.self, forKey: .role).map(NSAccessibility.Role.init(rawValue:)),
                subrole: fields.decodeIfPresent(String.self, forKey: .subrole).map(NSAccessibility.Subrole.init(rawValue:)), identifier: fields.decode(forKey: .identifier),
                label: fields.decode(forKey: .label), value: fields.decode(forKey: .value),
                attributes: fields.decode(forKey: .attributes, as: [String: AttributeScalar].self, default: [:]).keyed(as: NSAccessibility.Attribute.init(rawValue:)))
        }

        var searchKeys: [NSAccessibilitySearchKey] { role.flatMap { Self.searchKeys[$0] } ?? [.anyTypeSearchKey] }
    }

    public struct Selection: Sendable {
        public let root: Root
        public let candidates: Candidates
        public let criteria: Criteria
        public let attributes: [NSAccessibility.Attribute]
        public let details: Set<ElementSnapshotRequest.Detail>
        public let checkingSettable: [NSAccessibility.Attribute]
        public let offset: Int
        public let limit: Int
        public let maxArrayCount: Int?
        public let arrayOffsets: [NSAccessibility.Attribute: Int]
    }

    @TaggedDecodable public enum Parameter: Sendable {
        case scalar(value: AttributeScalar)
        case textMarker(bytes: Data)
        case textMarkerRange(start: Data, end: Data)
        case element(ref: ElementReference)
        case list(values: [Self])
    }

    @TaggedDecodable public enum Parameterized: Sendable {
        case stringForRange(start: Int, end: Int)
        case boundsForRange(start: Int, end: Int)
        case attributedStringForRange(start: Int, end: Int)
        case rtfForRange(start: Int, end: Int)
        case lineForIndex(index: Int)
        case rangeForLine(line: Int)
        case rangeForIndex(index: Int)
        case styleRangeForIndex(index: Int)
        case rangeForPosition(at: CGPoint)
        case layoutPointForScreenPoint(at: CGPoint)
        case screenPointForLayoutPoint(point: CGPoint)
        case layoutSizeForScreenSize(size: CGSize)
        case screenSizeForLayoutSize(size: CGSize)
        case cellForColumnAndRow(column: Int, row: Int)
        case indexForChild(child: ElementReference)
        case indexForChildInNavigationOrder(child: ElementReference)
        case convertRelativeFrame(frame: CGRect)
        case attribute(name: String, parameter: InterfaceQuery.Parameter)
    }

    public struct Results: Encodable, Sendable {
        @CasePathable public enum Observation<Element: Hashable & Sendable>: Hashable, Sendable {
            case read(AttributeObservation<Element>)
            case protected
        }

        public struct Attribute: Encodable, Sendable {
            public let name: String
            public let observation: Observation<ElementReference>
            public var count: Int? = nil
            public var offset: Int? = nil
            public var nextOffset: Int? = nil
            public var error: EncodedError? = nil
            public var countError: EncodedError? = nil
            public var referenceErrors: [Int: EncodedError]? = nil
            public var truncated: Bool? = nil
        }

        public struct Match: Encodable, Sendable {
            public let reference: ElementReference
            public let attributes: [Attribute]
            public let attributeNames: EncodedResult<[String]>?
            public let actions: EncodedResult<[Inspection.Result.Node.Action]>?
            public let parameterizedAttributes: EncodedResult<[String]>?
            public let writability: [String: EncodedResult<Bool>]?
        }

        public struct Parameterized: Encodable, Sendable {
            public let reference: ElementReference
            public let observation: Observation<ElementReference>
        }

        public let matches: [Match]
        public let visited: Int
        public let limits: [TraversalLimit]
        public var inspection: Inspection.Result? = nil
        public var parameterized: Parameterized? = nil
    }
}

@TaggedEncodable private enum Withheld { case protected }

extension InterfaceQuery.Results.Observation: Encodable where Element: Encodable {
    public func encode(to encoder: any Encoder) throws(any Error) {
        switch self {
        case .read(let observation): try observation.encode(to: encoder)
        case .protected: try Withheld.protected.encode(to: encoder)
        }
    }
}

extension InterfaceQuery.Results.Observation {
    init?(withholding protection: Result<Bool, AccessibilityError>) {
        switch protection {
        case .success(true): self = .protected
        case .success: return nil
        case .failure(let error): self = .read(AttributeObservation(error))
        }
    }

    var value: AttributeValue<Element>? { self[case: \.read]?[case: \.value] }

    fileprivate var isAnswered: Bool {
        switch self {
        case .read(.value(.malformed)), .read(.value(.unresolved)), .read(.value(.truncated)), .read(.value(.refused)), .read(.value(.null)): false
        case .read(.value), .protected: true
        case .read(.refused(let status)): status == .noValue || status == .attributeUnsupported
        case .read(.unanswered), .read(.null), .read(.missing), .read(.malformed): false
        }
    }

    func resolving<Other: Hashable & Sendable>(_ transform: (Element) -> Other?) -> InterfaceQuery.Results.Observation<Other> {
        switch self {
        case .read(let observation): .read(observation.resolving(transform))
        case .protected: .protected
        }
    }

    fileprivate static func metadata(_ attribute: NSAccessibility.Attribute) -> ((AttributeValue<Element>) -> Bool)? {
        switch attribute {
        case .role, .subrole: { $0.text != nil }
        case .enabled, .containsProtectedContent: { $0.flag != nil }
        case .position: { $0.point != nil }
        case .size: { $0.size != nil }
        case _: nil
        }
    }

    fileprivate func guarded(_ attribute: NSAccessibility.Attribute, by withheld: Self?) -> Self {
        withheld.map { hidden in Self.metadata(attribute).map { accepts in value.map(accepts) != false } == true ? self : hidden } ?? self
    }
}

extension InterfaceQuery.Results {
    struct Field<Reference: Hashable & Sendable>: Sendable {
        let name: NSAccessibility.Attribute
        let observation: Observation<Reference>
        fileprivate let page: ElementSnapshot<Reference>.Field?
        fileprivate let nextOffset: Int?
    }
}

extension InterfaceQuery.Results.Field {
    init(_ field: ElementSnapshot<Reference>.Field, limit: Int, withheld: InterfaceQuery.Results.Observation<Reference>? = nil) {
        let visible = withheld == nil ? field : nil
        self.init(
            name: field.name, observation: InterfaceQuery.Results.Observation.read(field.observation).guarded(field.name, by: withheld), page: visible,
            nextOffset: visible?.nextOffset(requesting: limit))
    }

    fileprivate var remaining: Int? { page.flatMap { field in field.count.map { $0 - field.offset } } }

    fileprivate func resolving<Other: Hashable & Sendable>(_ transform: (Reference) -> Other?) -> InterfaceQuery.Results.Field<Other> {
        let resolved = observation.resolving(transform)
        return .init(name: name, observation: resolved, page: resolved[case: \.read].flatMap { value in page?.projecting(value) }, nextOffset: nextOffset)
    }

    func bind(_ references: [Reference: ElementReference]) -> InterfaceQuery.Results.Attribute {
        let encoded = { (error: AccessibilityError) in EncodedError(AutomationError(error)) }
        return .init(
            name: name.rawValue, observation: observation.resolving { references[$0] }, count: page?.count, offset: page.flatMap { $0.offset > 0 ? $0.offset : nil }, nextOffset: nextOffset,
            error: page?.error.map(encoded), countError: page?.countError.map(encoded), referenceErrors: page?.referenceErrors.nonEmpty?.mapValues(encoded),
            truncated: page?.truncated == true ? true : nil)
    }
}

extension InterfaceQuery {
    struct Match: Sendable {
        let target: Element
        let attributes: [Results.Field<Element>]
        let metadata: ElementMetadata?
        let limits: [TraversalLimit]

        var references: some Sequence<Element> { attributes.lazy.flatMap { $0.observation.value?.references ?? [] } }

        func bindReferences(_ references: [Element: ElementReference]) -> Results.Match? {
            references[target].map { reference in Results.Match(reference: reference, attributes: attributes.map { $0.bind(references) }, metadata: metadata) }
        }
    }
}

extension InterfaceQuery.Selection {
    private struct TraversalPlan: Sendable {
        let starts: [SessionElement]
        let levels: Int?
        var countsBelow = false
        var order: TraversalOrder = .breadthFirst
        var cuts: OrderedSet<TraversalLimit> = []
    }

    fileprivate struct Projection: Sendable {
        let tests: [(attributes: [NSAccessibility.Attribute], accepts: @Sendable (AttributeValue<AXElementHandle>) -> Bool)]
        let tested: OrderedSet<NSAccessibility.Attribute>
        let ordinary: [NSAccessibility.Attribute]
        let collections: [NSAccessibility.Attribute]
        let testsContent: Bool
        let projectsContent: Bool
    }

    fileprivate func projection(maximum: Int) throws(AutomationError) -> Projection {
        let tests: [(attributes: [NSAccessibility.Attribute], accepts: @Sendable (AttributeValue<AXElementHandle>) -> Bool)] =
            [
                criteria.role.map { role in ([.role], { @Sendable value in value.text == role.rawValue }) },
                criteria.identifier.map { identifier in ([.identifier], { @Sendable value in value.text == identifier }) },
                criteria.label.map { label in ([.title, .description], { @Sendable value in value.text == label }) },
                criteria.subrole.map { subrole in ([.subrole], { @Sendable value in value.text == subrole.rawValue }) },
                criteria.value.map { wanted in ([.value], { @Sendable value in value.scalar == wanted }) }
            ].compactMap(\.self) + criteria.attributes.map { name, wanted in ([name], { @Sendable value in value.scalar == wanted }) }
        let tested = OrderedSet(tests.flatMap(\.attributes))
        let depth =
            switch candidates {
            case .descendants(let depth, _): depth ?? 0
            case .root, .children, .search: 0
            }
        let required = contentProtectionAttributes.union(tested)
        let count = attributes.count + required.subtracting(attributes).count
        let isBounded = depth >= 0 && offset >= 0 && limit >= 1 && count <= maximum && (maxArrayCount ?? 0) >= 0 && checkingSettable.count <= maximum && arrayOffsets.values.allSatisfy { $0 >= 0 }
        try AutomationError.require(isBounded, .invalidStep(field: .range, rules: [.invalidQueryBounds(maxProjectedAttributes: maximum)]))
        let requested = OrderedSet(attributes).subtracting(required).elements
        let isContent = { (name: NSAccessibility.Attribute) in InterfaceQuery.Results.Observation<AXElementHandle>.metadata(name) == nil }
        let (ordinary, collections) = requested.partitioned { name in
            AXUIElement.isCollection(name) || (arrayOffsets[name] != nil && isContent(name) && !Element.Names.scalarRelationships.contains(name))
        }
        return Projection(
            tests: tests, tested: tested, ordinary: ordinary, collections: collections, testsContent: tested.contains(where: isContent), projectsContent: requested.contains(where: isContent))
    }

    fileprivate func matches(
        _ projection: Projection, under root: SessionElement, in scope: ProcessInstance, via client: AccessibilityClient, budget: Int, handles: Int, startingAt start: SessionElement?
    ) async throws(AccessibilityError) -> (matches: [InterfaceQuery.Match], visited: Int, limits: [TraversalLimit]) {
        let plan = try await candidates(under: root, in: scope, via: client, budget: budget, startingAt: start)
        let width = max(1, client.policy.maxConcurrentRequests)
        let arrayLimit = min(budget, handles, maxArrayCount ?? InterfaceQuery.defaultLimit)
        let traversal = try await Traversal<SessionElement, InterfaceQuery.Match>(
            from: plan.starts, levels: plan.levels, countingBelow: plan.countsBelow, order: plan.order, offset: offset, limit: min(limit, handles), budget: budget, cuts: plan.cuts
        ).completed(maxConcurrent: width) { visits async throws(AccessibilityError) in
            try await visits.concurrentMap(maxConcurrent: width) { visit async throws(AccessibilityError) -> Traversal<SessionElement, InterfaceQuery.Match>.Reading? in
                do throws(AccessibilityError) {
                    return try await visit.node.read(in: scope, via: client) { raw throws(AccessibilityError) in
                        try read(visit, from: raw, projecting: projection, under: root, in: scope, via: client, arrayLimit: arrayLimit, handles: handles)
                    }
                } catch where error != .cancelled && visit.node != root { return nil }
            }
        }
        try AccessibilityError.checkCancellation()
        let matches = Array(traversal.matches)
        return (matches, traversal.visited, OrderedSet(traversal.limits).union(matches.flatMap(\.limits)).elements)
    }

    private func candidates(
        under root: SessionElement, in scope: ProcessInstance, via client: AccessibilityClient, budget: Int, startingAt start: SessionElement?
    ) async throws(AccessibilityError) -> TraversalPlan {
        switch candidates {
        case .root: return TraversalPlan(starts: [root], levels: nil)
        case .children: return TraversalPlan(starts: [root], levels: 1)
        case .descendants(let depth, let order): return TraversalPlan(starts: [root], levels: depth ?? .max, countsBelow: true, order: order)
        case .search(let keys, let visible, let direction, _, let text, let immediate):
            let categories = keys.isEmpty ? criteria.searchKeys : keys
            let exclusive = !keys.isEmpty || visible == true || direction != .next || start != nil || text != nil
            let capacity = min(budget, Int(UInt32.max) - 1)
            let predicate = SearchPredicate(
                keys: categories, direction: direction == .next ? .next : .previous, start: start?.bound(to: client), limit: capacity + 1, text: text, visibleOnly: visible,
                immediateDescendantsOnly: immediate)
            do throws(AccessibilityError) {
                return try await root.read(in: scope, via: client) { element throws(AccessibilityError) -> TraversalPlan in
                    let found = try element.unprotected { () throws(AccessibilityError) in try element.search(predicate, on: root.bound(to: client)) } ?? []
                    try start?.requireCurrent(in: scope)
                    let page = Array(found.lazy.filter { $0 != root.element && $0 != start?.element }.prefix(capacity))
                    let targets = SessionElement.scoped(page, in: scope)
                    let selected = page.compactMap { targets[$0] }
                    let limits: [(reason: TraversalLimit, reached: Bool)] = [(.nodes, found.count > capacity), (.unavailable, selected.count < page.count)]
                    return TraversalPlan(starts: selected, levels: nil, cuts: OrderedSet(limits.filter(\.reached).map(\.reason)))
                }
            } catch where error == .unsupported {
                return switch (exclusive, immediate) {
                case (true, _): TraversalPlan(starts: [], levels: nil, cuts: [.unavailable])
                case (false, true?): TraversalPlan(starts: [root], levels: 1)
                case (false, _): TraversalPlan(starts: [root], levels: .max, countsBelow: true)
                }
            }
        }
    }

    private func read(
        _ visit: Traversal<SessionElement, InterfaceQuery.Match>.Visit, from element: AXUIElement, projecting projection: Projection, under root: SessionElement, in scope: ProcessInstance,
        via client: AccessibilityClient, arrayLimit: Int, handles: Int
    ) throws(AccessibilityError) -> Traversal<SessionElement, InterfaceQuery.Match>.Reading {
        let required = contentProtectionAttributes.elements
        let decoding = AttributeDecoding(arrayLimit: arrayLimit)
        func readProtection() throws(AccessibilityError) -> (batch: AXUIElement.Attributes, withheld: InterfaceQuery.Results.Observation<AXElementHandle>?) {
            let read = element.attributes(required, required: Set(required), decoding: decoding)
            let protection = Result(catching: read.isProtected)
            try protection.failure.flatMap { $0 == .cancelled ? $0 : nil }?.raise()
            return try (protection.failure != nil && visit.node == root ? read.answered() : read, .init(withholding: protection))
        }
        let first = try readProtection()
        let initial = first.withheld
        func readable(_ names: [NSAccessibility.Attribute]) -> [NSAccessibility.Attribute] {
            initial == nil ? names : names.filter { InterfaceQuery.Results.Observation<AXElementHandle>.metadata($0) != nil }
        }
        let tested = element.attributes(visit.isCandidate ? readable(projection.tested.elements) : [], decoding: decoding)
        func observed(_ name: NSAccessibility.Attribute, by withheld: InterfaceQuery.Results.Observation<AXElementHandle>?) -> InterfaceQuery.Results.Observation<AXElementHandle> {
            .read(tested[name]?.observation ?? .missing).guarded(name, by: withheld)
        }
        let accepts = { (withheld: InterfaceQuery.Results.Observation<AXElementHandle>?) in
            projection.tests.allSatisfy { test in test.attributes.contains { observed($0, by: withheld).value.map(test.accepts) == true } }
        }
        let selected = visit.isCandidate && accepts(initial)
        let names = selected ? attributes : []
        let projected = element.attributes(selected ? readable(projection.ordinary) : [], decoding: decoding)
        let collections = selected ? readable(projection.collections) : []
        func fetch(_ name: NSAccessibility.Attribute, offset: Int, limit: Int, decoding: AttributeDecoding) throws(AccessibilityError) -> ElementSnapshot<AXElementHandle>.Field {
            let reply = element.observedField(name, offset: offset, limit: limit, decoding: decoding)
            try AccessibilityError.require(reply.error != .cancelled && reply.countError != .cancelled, .cancelled)
            return reply
        }
        let fetched: [ElementSnapshot<AXElementHandle>.Field] = try collections.map { name throws(AccessibilityError) in
            try fetch(name, offset: arrayOffsets[name, default: 0], limit: arrayLimit, decoding: decoding)
        }
        let pages = fetched.keyed(by: \.name)
        let prefix = pages[.children].flatMap { $0.offset == 0 ? $0 : nil }
        let page: Result<(elements: [AXUIElement], truncated: Bool), AccessibilityError>? =
            switch (initial, visit.childLimit, prefix) {
            case (nil, let limit?, let field?) where min(limit, field.count ?? limit) <= arrayLimit: nil
            case (nil, let limit?, _): Result { () throws(AccessibilityError) in try element.elements(.children, limit: limit) }
            case (.some, _, _), (nil, nil, _): nil
            }
        let children: ElementSnapshot<AXElementHandle>.Field? =
            switch (page, prefix, visit.childLimit) {
            case (.failure(let failure)?, nil, let limit?) where [.malformed, .null, .missing].contains(failure):
                try fetch(.children, offset: 0, limit: limit, decoding: AttributeDecoding(arrayLimit: limit))
            case (_, _, _): prefix
            }
        let readsMetadata = selected && initial == nil && (!details.isEmpty || !checkingSettable.isEmpty)
        let sampled = readsMetadata ? element.snapshotMetadata(for: .init(attributes: [], details: details, checkingSettable: checkingSettable), from: projected, limit: arrayLimit) : nil
        let (metadata, omitted) = (sampled?.metadata, sampled?.truncated == true)
        let readsContent = metadata != nil || visit.childLimit != nil || (visit.isCandidate && projection.testsContent) || (selected && projection.projectsContent)
        let (latest, protected) = initial == nil && readsContent ? try readProtection() : first
        let matches = selected && (protected == nil || accepts(protected))
        let visible = protected == nil ? metadata : nil
        try AccessibilityError.checkCancellation()
        let fields: [InterfaceQuery.Results.Field<AXElementHandle>] = names.map { name in
            let batch =
                switch name {
                case _ where required.contains(name): latest
                case _ where projection.tested.contains(name): tested
                case _: projected
                }
            let field = pages[name] ?? batch[name] ?? .init(name: name, observation: .missing, error: batch.error(for: name))
            return .init(field, limit: arrayLimit, withheld: protected)
        }
        let slots = children?.observation.projected?.list ?? []
        let (successors, truncated, complete): ([AXUIElement], Bool, Bool) =
            switch (page, protected, visit.childLimit) {
            case (.failure(let error)?, _, _) where error == .cancelled: throw error
            case (_, .some, _), (_, _, nil): ([], false, true)
            case (.success(let value)?, nil, _): (value.elements, value.truncated, true)
            case (.failure(let error)?, nil, _) where visit.node == root && slots.isEmpty: throw error
            case (_, nil, let limit?): (slots.prefix(limit).compactMap { $0.element?.element }, (children?.count ?? slots.count) > limit, page == nil)
            }
        let references = fields.lazy.flatMap { $0.observation.value?.references ?? [] }
        let nested = Array(references.map(\.element).filter { $0 != visit.node.element }.uniqued().prefix(handles))
        let projectedHandles = nested.prefix(handles - 1)
        let identities = OrderedSet(chain(successors, projectedHandles))
        let scoped = SessionElement.scoped(identities.elements, in: scope)
        let reachable = successors.compactMap { scoped[$0] }
        let available = complete && scoped.count == identities.count && (protected?.isAnswered ?? true)
        let target = visit.node.bound(to: client)
        let related = projectedHandles.lazy.compactMap { scoped[$0] }.map { ($0.element, $0.bound(to: client)) }
        let bindings = Dictionary(uniqueKeysWithValues: chain(CollectionOfOne((visit.node.element, target)), related))
        let more = fields.contains { field in field.page?.truncated == true || field.nextOffset != nil || (field.remaining ?? 0) > arrayLimit }
        let clipped = protected == nil && (decoding.truncated || more || omitted)
        let cuts: [(TraversalLimit, Bool)] = [(.array, clipped), (.results, nested.count == handles)]
        let match: InterfaceQuery.Match? =
            matches ? .init(target: target, attributes: fields.map { field in field.resolving { bindings[$0.element] } }, metadata: visible, limits: cuts.filter(\.1).map(\.0)) : nil
        let failedTest = visit.isCandidate && projection.tested.contains { name in tested.error(for: name) != nil || !observed(name, by: protected).isAnswered }
        let completeFields = fields.allSatisfy { field in
            switch (field.remaining, field.observation.value?.list) {
            case _ where field.page?.error != nil || field.page?.countError != nil || field.page?.referenceErrors.isEmpty == false: false
            case (let count?, let page?): page.count == min(arrayLimit, count) && (field.name != .children || page.allSatisfy { $0.element != nil })
            case (let count?, nil) where count > 0: false
            case (_, _): field.observation.isAnswered
            }
        }
        return .init(children: reachable, isTruncated: truncated, match: match, isComplete: available && !failedTest && completeFields && visible?.failures.isEmpty != false)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Dictionary where Key == String { func keyed<Name: Hashable>(as name: (String) -> Name) -> [Name: Value] { [Name: Value](map { key, value in (name(key), value) }) { _, latest in latest } } }

extension KeyedDecodingContainer where Key == StringCodingKey {
    fileprivate func decode(forKey key: Key, as _: [NSAccessibilitySearchKey].Type, default keys: @autoclosure () -> [NSAccessibilitySearchKey]) throws(any Error) -> [NSAccessibilitySearchKey] {
        contains(key) ? try decode([String].self, forKey: key).map(NSAccessibilitySearchKey.init(rawValue:)) : keys()
    }
}

extension AXUIElement { func requiredFlag(_ attribute: NSAccessibility.Attribute) throws(AccessibilityError) -> Bool { try observation(of: attribute).requiredValue().flag.required() } }

extension ApplicationSession {

    // --- [ACTIONS]

    func invoke(_ action: NSAccessibility.Action, on reference: ElementReference) async throws(AutomationError) -> ActionStep.StepOutcome {
        try requireOpen()
        let target = try scopedElement(reference)
        let isModal = open.values.contains { container in container.modal && !container.closed }
        let asked = accessibility.currentInstant()
        let location = try await placement(of: isModal ? target : nil)
        try requireCurrent(.element(ref: reference), target: target, since: asked)
        try requireReachable(control: isModal ? reference : nil, window: location?.window, point: location?.point)
        let answer = try await AutomationError.catching {
            try await target.read(in: instance.process, via: accessibility, call: .action) { element throws(AccessibilityError) -> (isEnabled: Bool, offered: [String]?) in
                let isEnabled = try element.requiredFlag(.enabled)
                try AccessibilityError.checkCancellation()
                let status = try isEnabled ? element.perform(action, reportingFailure: false) : .success
                try (status == .actionUnsupported ? .success : status).check(call: .action)
                return (isEnabled, status == .actionUnsupported ? (try? element.actions())?.map(\.rawValue) ?? [] : nil)
            }
        }
        try AutomationError.require(answer.isEnabled, .disabled)
        try answer.offered.map { names in AutomationError.unmatched(SearchError(subject: "action", query: action.rawValue, candidates: names)) }?.raise()
        return ActionStep.StepOutcome(proof: .accepted)
    }

    private func placement(of target: SessionElement?) async throws(AutomationError) -> (window: CGWindowID?, point: CGPoint?)? {
        try await AutomationError.catching {
            try await target?.read(in: instance.process, via: accessibility) { element throws(AccessibilityError) -> (window: CGWindowID?, point: CGPoint?) in
                let placed = try element.attributes([.window, .activationPoint, .position, .size, .frame]).answered()
                let point = placed.values[.activationPoint]?.point ?? placed.values.frame.map { frame in CGPoint(x: frame.midX, y: frame.midY) }
                let window: CGWindowID? =
                    switch try element.associatedWindow(for: target?.receiver.pid) {
                    case let number?: number
                    case nil: try placed.element(.window)?.associatedWindow()
                    }
                return (window, point)
            }
        }
    }

    // --- [QUERIES]

    public func query(_ request: InterfaceQuery) async throws(AutomationError) -> InterfaceQuery.Results {
        try requireOpen()
        return switch request {
        case .inspect(let root, let inspection): try await inspect(inspection, under: root)
        case .parameterized(let root, let attribute): try await policy.limits.references <= 0 ? .init(matches: [], visited: 0, limits: [.results]) : parameterized(attribute, under: root)
        case .select(let selection): try await select(selection)
        }
    }

    private func select(_ selection: InterfaceQuery.Selection) async throws(AutomationError) -> InterfaceQuery.Results {
        let projection = try selection.projection(maximum: policy.limits.projectedAttributes)
        let exhausted: [(limit: TraversalLimit, remaining: Int)] = [(.nodes, policy.limits.nodes), (.results, policy.limits.references)].filter { $0.1 <= 0 }
        return try await exhausted.isEmpty ? matches(of: selection, projecting: projection) : .init(matches: [], visited: 0, limits: [exhausted[0].limit])
    }

    private func matches(of selection: InterfaceQuery.Selection, projecting projection: InterfaceQuery.Selection.Projection) async throws(AutomationError) -> InterfaceQuery.Results {
        let root = try await queryRoot(selection.root)
        try requireOpen()
        let start = try resolveSearchStart(selection.candidates, under: root)
        let asked = accessibility.currentInstant()
        let found = try await AutomationError.catching {
            try await selection.matches(projection, under: root, in: instance.process, via: accessibility, budget: policy.limits.nodes, handles: policy.limits.references, startingAt: start)
        }
        try requireCurrent(selection.root, target: root, since: asked)
        try AutomationError.require(try resolveSearchStart(selection.candidates, under: root) == start, .unanswered)
        let identities = OrderedSet(found.matches.lazy.map(\.target)).union(found.matches.lazy.flatMap(\.references))
        let (references, cuts) = bind(identities)
        let matches = found.matches.compactMap { $0.bindReferences(references) }
        return InterfaceQuery.Results(matches: matches, visited: found.visited, limits: OrderedSet(found.limits).union(cuts).elements)
    }

    private func resolveSearchStart(_ candidates: InterfaceQuery.Candidates, under root: SessionElement) throws(AutomationError) -> SessionElement? {
        switch candidates {
        case .search(_, _, _, let reference?, _, _):
            let start = try scopedElement(reference)
            try AutomationError.require(start.receiver == root.receiver && start.owner == root.owner, .outsideClaim)
            return start
        case .search, .root, .children, .descendants: return nil
        }
    }

    func requireCurrent(_ root: InterfaceQuery.Root, target: SessionElement, since asked: ContinuousClock.Instant) throws(AutomationError) {
        try requireOpen(since: asked)
        let current =
            switch root {
            case .element(let ref): try scopedElement(ref) == target
            case .application, .window, .focused, .point: target.isCurrent(in: instance.process)
            }
        try AutomationError.require(current, .unanswered)
    }

    func queryRoot(_ root: InterfaceQuery.Root) async throws(AutomationError) -> SessionElement {
        switch root {
        case .element(let ref): return try scopedElement(ref)
        case .window(let number): return try await queryWindow(number)
        case .application: return try queryTarget(applicationRoot)
        case .point(let point, let number): return try await queryPoint(point, in: number)
        case .focused:
            let focused = await Result { () async throws(AccessibilityError) in try await applicationRoot.focusedUIElement() }
            return try queryTarget(focused.available(as: { AutomationError($0) }))
        }
    }

    private func queryTarget(_ element: Element?) throws(AutomationError) -> SessionElement {
        try AutomationError.require(element.flatMap(SessionElement.init).flatMap { target in target.isCurrent(in: instance.process) ? target : nil }, or: .absent)
    }

    private func queryPoint(_ point: CGPoint, in number: CGWindowID?) async throws(AutomationError) -> SessionElement {
        try AutomationError.require(Float(point.x).isFinite && Float(point.y).isFinite, .outsideDisplays)
        let window = try number.map { number throws(AutomationError) in
            let record = try AutomationError.require(AutomationError.catching { try connection.window(id: number, reading: []) }, or: .absent)
            try AutomationError.require(record.bounds.contains(point), .outsideWindow)
            return record
        }
        let source = try window.map { window throws(AutomationError) in try windowApplication(window).bound(to: accessibility) } ?? accessibility.systemWide
        let reached = try await AutomationError.catching { try await source.hitTest(at: point, scope: window == nil ? .target : .targetThenSystemWide)?.element }
        let hit = try queryTarget(reached)
        switch window {
        case nil: return hit
        case let window?:
            let current = try await AutomationError.catching { try await connection.window(for: hit.bound(to: accessibility), reading: []) }
            let sharesOwner = current.map { record in window.sameOwner(as: record) } == true
            let isInPlace = current?.bounds == window.bounds
            try AutomationError.require(sharesOwner && isInPlace && hit.isCurrent(in: instance.process), .absent)
            return hit
        }
    }

    private func windowApplication(_ window: WindowRecord) throws(AutomationError) -> SessionElement {
        let application = try AutomationError.catching { try accessibility.application(pid: window.ownerPID) }
        return try queryTarget(application)
    }

    private func queryWindow(_ number: CGWindowID) async throws(AutomationError) -> SessionElement {
        let records = try AutomationError.catching { try connection.windows(reading: [.title]) }
        let (scope, service, budget) = (instance.process, accessibility, policy.limits.nodes)
        let row = try AutomationError.require(records[id: number], or: .absent)
        let app = try windowApplication(row)
        let page = try await AutomationError.catching {
            try await app.read(in: scope, via: service) { target throws(AccessibilityError) -> (windows: [SessionElement], failure: AccessibilityError?) in
                let count = Result { () throws(AccessibilityError) in try target.count(of: .windows) }
                try AccessibilityError.checkCancellation()
                let listing = Result { () throws(AccessibilityError) in try target.windows() }
                try AccessibilityError.checkCancellation()
                let (handles, failures) = listing.success?.windowCandidates ?? ([], listing.failure.map { [$0] } ?? [])
                let sampled = handles.prefix(budget).map(\.element)
                let scoped = SessionElement.scoped(sampled, in: scope)
                let listed = listing.success?.observations.first { $0.name == .windows }?.observation[case: \.value]?.list?.count ?? 0
                let isComplete = scoped.count == sampled.count && (try? count.get()) == listed
                let cut: AccessibilityError? = handles.count > budget ? .incomplete(.nodes) : isComplete ? nil : .incomplete(.unavailable)
                return (sampled.compactMap { scoped[$0] }, failures.first ?? count.failure ?? cut)
            }
        }
        try requireOpen()
        func unique(_ rows: IdentifiedArrayOf<WindowRecord>) -> Bool {
            rows.lazy.filter { $0.ownerPID == row.ownerPID && $0.bounds == row.bounds && $0.title == row.title }.map(\.id).elementsEqual([number])
        }
        let fallback = page.failure == nil && row.bounds.isFiniteNonEmpty && row.title?.isEmpty == false && unique(records)
        let outcomes = await page.windows.concurrentMap(maxConcurrent: max(1, service.policy.maxConcurrentRequests)) { candidate in
            await Result { () async throws(AccessibilityError) -> (target: SessionElement, direct: Bool)? in
                try await candidate.read(in: scope, via: service) { element throws(AccessibilityError) -> (target: SessionElement, direct: Bool)? in
                    let reported = try element.associatedWindow(for: candidate.receiver.pid)
                    let projected = reported.flatMap { records.projected($0, receiver: candidate.receiver.pid, owner: candidate.owner.pid)?.id }
                    switch reported {
                    case number? where candidate.owner == app.owner || candidate.receiver == app.owner: return (candidate, true)
                    case .some where fallback && candidate.owner != candidate.receiver && projected == number: return (candidate, false)
                    case nil where fallback && candidate.owner == app.owner:
                        let names: [NSAccessibility.Attribute] = [.position, .size, .title]
                        let values = try element.unprotected { () throws(AccessibilityError) in try element.attributes(names, required: Set(names)).answered() }
                        let frame = try values?.values.frame.required(or: .incomplete(.unavailable))
                        let title = try values.map { fields throws(AccessibilityError) in try (fields.value(.title)?.text).required(or: .incomplete(.unavailable)) }
                        return frame == row.bounds && title == row.title ? (candidate, false) : nil
                    case .some, nil: return nil
                    }
                }
            }
        }
        try requireOpen()
        let matches: [(target: SessionElement, direct: Bool)] = outcomes.compactMap { try? $0.get() }
        let direct = matches.filter(\.direct)
        let candidates = direct.isEmpty ? matches : direct
        let match =
            switch (candidates.first, page.failure ?? outcomes.firstNonNil { $0.failure }) {
            case _ where candidates.count > 1: throw AutomationError.unmatched(SearchError(subject: "accessibility window", reason: .ambiguous))
            case (let match?, _) where match.direct: match
            case (_, let error?): throw AutomationError(error)
            case (let match?, nil): match
            case (nil, nil): throw AutomationError.absent
            }
        let current = try AutomationError.catching { try connection.windows(match.direct ? .ids([number]) : .all, reading: [.title]) }
        let isOwned = current[id: number].map(row.sameOwner(as:)) == true && (match.direct || unique(current))
        try AutomationError.require(isOwned && app.isCurrent(in: scope) && match.target.isCurrent(in: scope), .absent)
        return match.target
    }

    // --- [PARAMETERIZED_ATTRIBUTES]

    public func value<Input: Sendable, Value: Sendable>(
        of attribute: ParameterizedAttribute<Input, Value>, passing parameter: Input, on reference: ElementReference
    ) async throws(AutomationError) -> Value? {
        try requireOpen()
        let target = try scopedElement(reference)
        let bound = target.bound(to: accessibility)
        let read = try await AutomationError.catching {
            try await target.read(in: instance.process, via: accessibility, call: attribute.call) { element throws(AccessibilityError) -> Value?? in
                try element.unprotected(call: attribute.call) { () throws(AccessibilityError) in try attribute.value(passing: parameter, on: bound) }
            }
        }
        let value = try AutomationError.require(read, or: .secureField)
        let closing = attribute.call == .read ? AutomationError.failure { () throws(AutomationError) in try requireOpen() } : nil
        try closing?.raise()
        return value
    }

    public func cell(column: Int, row: Int, in table: ElementReference) async throws(AutomationError) -> ElementReference? {
        let related = try await value(of: Element.Names().cellForColumnAndRow, passing: (column: column, row: row), on: table)
        let reference = bind(related)
        pruneHandles()
        return reference
    }

    private func parameterized(_ request: InterfaceQuery.Parameterized, under root: InterfaceQuery.Root) async throws(AutomationError) -> InterfaceQuery.Results {
        let target = try await queryRoot(root)
        try requireOpen()
        let asked = accessibility.currentInstant()
        let client = accessibility
        let process = instance.process
        let element = target.bound(to: client)
        let names = Element.Names()
        let timeout = policy.requests.messagingTimeout
        let maximum = policy.limits.textRangeLength
        let illegal = AutomationError(AccessibilityError(.illegalArgument, process: target.receiver))
        func observe<Input: Sendable, Value: Sendable>(
            _ attribute: ParameterizedAttribute<Input, Value>, passing input: Input, fallback: (@Sendable (AXUIElement) throws(AccessibilityError) -> AttributeObservation<Element>?)? = nil,
            projecting: @escaping @Sendable (Value) -> AttributeValue<Element>?
        ) async throws(AutomationError) -> InterfaceQuery.Results.Observation<Element> {
            try await AutomationError.catching {
                try await target.read(in: process, via: client, timeout: timeout) { raw throws(AccessibilityError) in
                    do throws(AccessibilityError) {
                        let direct = try raw.unprotected { () throws(AccessibilityError) in try attribute.observation(passing: input, on: element, projecting: projecting) }
                        let observed: AttributeObservation<Element>? =
                            switch (direct, fallback) {
                            case (.refused(let status)?, let recover?) where [.attributeUnsupported, .parameterizedAttributeUnsupported, .notImplemented].contains(status):
                                try raw.unprotected { () throws(AccessibilityError) in try recover(raw) ?? .refused(status) }
                            case (_, _): direct
                            }
                        return switch observed {
                        case nil: .protected
                        case .value(.malformed)?: .read(.malformed)
                        case let native?: .read(native)
                        }
                    } catch where [.malformed, .missing, .null].contains(error) { return .read(AttributeObservation(error)) }
                }
            }
        }
        func read<Value: Sendable>(
            _ attribute: ParameterizedAttribute<Range<Int>, Value>, _ start: Int, _ end: Int, markers: ParameterizedAttribute<TextMarkerRange, Value>? = nil,
            projecting: @escaping @Sendable (Value) -> AttributeValue<Element>
        ) async throws(AutomationError) -> InterfaceQuery.Results.Observation<Element> {
            try AutomationError.require(start >= 0 && end >= start && end < Int.max && end - start <= maximum, illegal)
            let offsets = start..<end
            @Sendable func project(_ output: Value) -> AttributeValue<Element>? {
                let value = projecting(output)
                return (value.string?.utf16.count ?? 0) <= offsets.count ? value : .malformed
            }
            let fallback = markers.map { marker in
                { @Sendable (raw: AXUIElement) throws(AccessibilityError) -> AttributeObservation<Element>? in
                    do throws(AccessibilityError) {
                        return try element.textMarkerRange(for: offsets, on: raw).map { range throws(AccessibilityError) in try marker.observation(passing: range, on: element, projecting: project) }
                    } catch .accessibility(let status) where [.illegalArgument, .notEnoughPrecision].contains(status.code) { return .refused(status.code) }
                }
            }
            return try await observe(attribute, passing: offsets, fallback: fallback, projecting: project)
        }
        func index(_ attribute: ParameterizedAttribute<Element, Int?>, of reference: ElementReference) async throws(AutomationError) -> InterfaceQuery.Results.Observation<Element> {
            try await observe(attribute, passing: scopedElement(reference).bound(to: client)) { $0.map(AttributeValue<Element>.integer(value:)) }
        }
        @Sendable func range(_ value: Range<Int>) -> AttributeValue<Element>? { value.count <= maximum ? .characterRange(value) : .truncated }
        let observation: InterfaceQuery.Results.Observation<Element> =
            switch request {
            case .stringForRange(let start, let end): try await read(names.stringForRange, start, end, markers: names.stringForMarkerRange, projecting: AttributeValue.text(value:))
            case .boundsForRange(let start, let end): try await read(names.boundsForRange, start, end, markers: names.boundsForMarkerRange, projecting: AttributeValue.rect(value:))
            case .attributedStringForRange(let start, let end):
                try await read(names.attributedStringForRange, start, end, markers: names.attributedStringForMarkerRange, projecting: AttributeValue.attributedText(value:))
            case .rtfForRange(let start, let end): try await read(names.rtfForRange, start, end, projecting: AttributeValue.data(value:))
            case .lineForIndex(let index): try await observe(names.lineForIndex, passing: index) { .integer(value: $0) }
            case .rangeForLine(let line): try await observe(names.rangeForLine, passing: line, projecting: range)
            case .rangeForIndex(let index): try await observe(names.rangeForIndex, passing: index, projecting: range)
            case .styleRangeForIndex(let index): try await observe(names.styleRangeForIndex, passing: index, projecting: range)
            case .layoutPointForScreenPoint(let point): try await observe(names.layoutPointForScreenPoint, passing: point, projecting: AttributeValue.point(value:))
            case .screenPointForLayoutPoint(let point): try await observe(names.screenPointForLayoutPoint, passing: point, projecting: AttributeValue.point(value:))
            case .layoutSizeForScreenSize(let size): try await observe(names.layoutSizeForScreenSize, passing: size, projecting: AttributeValue.size(value:))
            case .screenSizeForLayoutSize(let size): try await observe(names.screenSizeForLayoutSize, passing: size, projecting: AttributeValue.size(value:))
            case .rangeForPosition(let point): try await observe(names.rangeForPosition, passing: point, projecting: range)
            case .cellForColumnAndRow(let column, let row) where (0..<Int.max).contains(column) && (0..<Int.max).contains(row):
                try await observe(names.cellForColumnAndRow, passing: (column: column, row: row)) { .element(id: $0) }
            case .cellForColumnAndRow: throw illegal
            case .indexForChild(let reference): try await index(names.indexForChildUIElement, of: reference)
            case .indexForChildInNavigationOrder(let reference): try await index(names.indexForChildUIElementInNavigationOrder, of: reference)
            case .convertRelativeFrame(let frame): try await observe(names.convertRelativeFrame, passing: frame, projecting: AttributeValue.rect(value:))
            case .attribute(let name, let parameter):
                try await observe(ParameterizedAttribute<AttributeValue<Element>, AttributeValue<Element>>(.init(rawValue: name)), passing: value(of: parameter)) { $0 }
            }
        try requireCurrent(root, target: target, since: asked)
        let identities = OrderedSet([element]).union(observation.value?.references ?? [])
        let (references, limits) = bind(identities)
        let reference = try AutomationError.require(references[element], or: .system(.noSuchProcess))
        let result = InterfaceQuery.Results.Parameterized(reference: reference, observation: observation.resolving { references[$0] })
        return .init(matches: [], visited: 1, limits: limits, parameterized: result)
    }

    private func value(of parameter: InterfaceQuery.Parameter) throws(AutomationError) -> AttributeValue<Element> {
        switch parameter {
        case .scalar(let value): AttributeValue(value)
        case .textMarker(let bytes): .textMarker(bytes: bytes)
        case .textMarkerRange(let start, let end): .textMarkerRange(start: start, end: end)
        case .element(let reference): .element(id: try scopedElement(reference).bound(to: accessibility))
        case .list(let values): .list(values: try values.map { value throws(AutomationError) in try self.value(of: value) })
        }
    }

    // --- [REFERENCES]

    func bind(_ identities: OrderedSet<Element>) -> (references: [Element: ElementReference], limits: [TraversalLimit]) {
        let scope = instance.process
        let current: [(element: Element, target: SessionElement)] = identities.compactMap { element in
            SessionElement(element).flatMap { target in element.client === accessibility && target.isCurrent(in: scope) ? (element: element, target: target) : nil }
        }
        let selected = current.prefix(policy.limits.references)
        let held = Set(elementReferences.liveHandleIDs)
        let (existing, new) = selected.partitioned { _, target in elementReferences.identities[target.element].map(held.contains) != true }
        let references = Dictionary(uniqueKeysWithValues: chain(existing, new).map { element, target in (element, bind(target)) })
        pruneHandles()
        let limits: [(reason: TraversalLimit, reached: Bool)] = [(.unavailable, current.count < identities.count), (.results, selected.count < current.count)]
        return (references, limits.filter(\.reached).map(\.reason))
    }

    func bind(_ element: AXUIElement) -> ElementReference? { bind(try? elementReferences.binding(for: element)) }

    private func bind(_ element: Element?) -> ElementReference? {
        element.flatMap(SessionElement.init).flatMap { target in policy.limits.references > 0 && target.isCurrent(in: instance.process) ? bind(target) : nil }
    }

    func bind(_ target: SessionElement) -> ElementReference {
        let id = intern(target.bound(to: accessibility))
        return .bound(ElementReference.Slot(session: referenceScope, slot: elementReferences.bind(target, id: id)))
    }

    func element(_ reference: ElementReference) throws(AutomationError) -> AXUIElement { try scopedElement(reference).element }

    func scopedElement(_ reference: ElementReference, matching expected: (id: ElementID, binding: Element)? = nil) throws(AutomationError) -> SessionElement {
        let (process, containers) = (instance.process, open.values)
        return try elementReferences.resolve(
            reference, session: referenceScope, matching: expected, binding: { SessionElement($0, in: process) }, current: { $0.isCurrent(in: process) }, nearest: { $0.nearest(in: containers) })
    }
}
