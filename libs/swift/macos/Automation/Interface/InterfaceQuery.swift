public import AccessibilityControl
internal import Algorithms
public import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
public import CasePaths
internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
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

@CasePathable @dynamicMemberLookup public enum ElementReference: Codable, Hashable, Sendable {
    public struct Slot: Codable, Hashable, Sendable {
        let session: UUID
        let slot: Int
    }

    case control(Int)
    case bound(Slot)

    public init(from decoder: any Decoder) throws(any Error) {
        let value = try decoder.singleValueContainer()
        self =
            switch try value.decodeIfMatching(Int.self) {
            case let number?: .control(number)
            case nil: .bound(try value.decode(Slot.self))
            }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        switch self {
        case .control(let number): try number.encode(to: encoder)
        case .bound(let slot): try slot.encode(to: encoder)
        }
    }
}

public enum InterfaceQuery: Decodable, Sendable {
    @TaggedDecodable public enum Root: Sendable {
        case application
        case window(id: CGWindowID)
        case focused
        case point(at: CGPoint, window: CGWindowID? = nil)
        case element(ref: ElementReference)
    }

    public enum Candidates: Decodable, Sendable {
        private enum CodingKeys: String, CodingKey {
            case tag = "_tag"
            case depth
            case order
            case keys
            case visibleOnly
            case direction
            case start
            case text
            case immediateDescendantsOnly
        }

        private enum Tag: String, Decodable {
            case root
            case children
            case descendants
            case search
        }

        case root
        case children
        case descendants(depth: Int? = nil, order: TraversalOrder = .breadthFirst)
        case search(
            keys: [NSAccessibilitySearchKey] = [], visibleOnly: Bool? = nil, direction: SearchPredicate.Direction = .next, start: ElementReference? = nil, text: String? = nil,
            immediateDescendantsOnly: Bool? = nil)

        public init(from decoder: any Decoder) throws(any Error) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            self =
                switch try fields.decode(Tag.self, forKey: .tag) {
                case .root: .root
                case .children: .children
                case .descendants: try .descendants(depth: fields.decodeIfPresent(Int.self, forKey: .depth), order: fields.decodeIfPresent(TraversalOrder.self, forKey: .order) ?? .breadthFirst)
                case .search:
                    try .search(
                        keys: (fields.decodeIfPresent([String].self, forKey: .keys) ?? []).map(NSAccessibilitySearchKey.init(rawValue:)),
                        visibleOnly: fields.decodeIfPresent(Bool.self, forKey: .visibleOnly), direction: fields.decodeIfPresent(SearchPredicate.Direction.self, forKey: .direction) ?? .next,
                        start: fields.decodeIfPresent(ElementReference.self, forKey: .start), text: fields.decodeIfPresent(String.self, forKey: .text),
                        immediateDescendantsOnly: fields.decodeIfPresent(Bool.self, forKey: .immediateDescendantsOnly))
                }
        }
    }

    @MemberwiseInit(.public) public struct Criteria: Decodable, Sendable {
        private enum CodingKeys: CodingKey {
            case role
            case identifier
            case label
            case value
        }

        @Init(default: nil) public var role: NSAccessibility.Role?
        @Init(default: nil) public var identifier: String?
        @Init(default: nil) public var label: String?
        @Init(default: nil) public var value: AttributeScalar?

        public init(from decoder: any Decoder) throws(any Error) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            self = try Self(
                role: fields.decodeIfPresent(String.self, forKey: .role).map(NSAccessibility.Role.init(rawValue:)), identifier: fields.decodeIfPresent(String.self, forKey: .identifier),
                label: fields.decodeIfPresent(String.self, forKey: .label), value: fields.decodeIfPresent(AttributeScalar.self, forKey: .value))
        }

        var searchKeys: [NSAccessibilitySearchKey] {
            switch role {
            case .button?, .popUpButton?: [.buttonSearchKey, .controlSearchKey]
            case .checkBox?: [.checkBoxSearchKey, .buttonSearchKey, .controlSearchKey]
            case .colorWell?, .incrementor?, .slider?: [.controlSearchKey]
            case .headingRole?: [.headingSearchKey]
            case .link?: [.linkSearchKey]
            case .outline?: [.outlineSearchKey, .controlSearchKey]
            case .radioGroup?: [.radioGroupSearchKey]
            case .table?: [.tableSearchKey, .controlSearchKey]
            case .textArea?, .textField?: [.textFieldSearchKey, .controlSearchKey]
            default: [.anyTypeSearchKey]
            }
        }

        fileprivate var tests: [(attributes: [NSAccessibility.Attribute], accepts: (AttributeValue<AXElementHandle>) -> Bool)] {
            [
                role.map { role in ([.role], { value in value.text == role.rawValue }) }, identifier.map { identifier in ([.identifier], { value in value.text == identifier }) },
                label.map { label in ([.title, .description], { value in value.text == label }) }, value.map { wanted in ([.value], { value in value.scalar == wanted }) }
            ].compactMap(\.self)
        }
    }

    public struct Results: Encodable, Sendable {
        @TaggedEncodable public enum Observation<Element: Hashable & Sendable>: Sendable {
            case value(value: AttributeValue<Element>)
            case refused(code: Int32)
            case unanswered
            case null
            case missing
            case malformed
            case protected

            func compactMap<Other: Hashable & Sendable>(_ transform: (Element) -> Other?) -> Observation<Other> {
                switch self {
                case .value(let value): .value(value: value.resolving(transform))
                case .refused(let code): .refused(code: code)
                case .unanswered: .unanswered
                case .null: .null
                case .missing: .missing
                case .malformed: .malformed
                case .protected: .protected
                }
            }
        }

        public struct Attribute: Encodable, Sendable {
            public let name: String
            public let observation: Observation<ElementReference>
            public var count: Int? = nil
            public var offset: Int? = nil
            public var nextOffset: Int? = nil
            public var error: EncodedError? = nil
            public var countError: EncodedError? = nil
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

    public static let defaultAttributes: [NSAccessibility.Attribute] = [.role, .identifier, .title]
    public static let defaultLimit = 32

    public struct Selection: Sendable {
        public let root: Root
        public let candidates: Candidates
        public let criteria: Criteria
        public let attributes: [NSAccessibility.Attribute]
        public let details: Set<Inspection.Detail>
        public let checkingSettable: [NSAccessibility.Attribute]
        public let offset: Int
        public let limit: Int
        public let maxArrayCount: Int?
        public let arrayOffsets: [NSAccessibility.Attribute: Int]
    }

    case select(Selection)
    case inspect(root: Root, inspection: Inspection)
    case parameterized(root: Root, attribute: Parameterized)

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
    }

    public init(
        root: Root = .application, candidates: Candidates? = nil, matching criteria: Criteria = Criteria(), attributes: [NSAccessibility.Attribute] = defaultAttributes,
        details: Set<Inspection.Detail> = [], checkingSettable: [NSAccessibility.Attribute] = [], offset: Int = 0, limit: Int = defaultLimit, maxArrayCount: Int? = nil,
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
        let root = try fields.decodeIfPresent(Root.self, forKey: .root) ?? .application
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
                    root: root, candidates: fields.decodeIfPresent(Candidates.self, forKey: .candidates), matching: fields.decodeIfPresent(Criteria.self, forKey: .matching) ?? Criteria(),
                    attributes: fields.decodeIfPresent([String].self, forKey: .attributes)?.map(NSAccessibility.Attribute.init(rawValue:)) ?? Self.defaultAttributes,
                    details: fields.decodeIfPresent(Set<Inspection.Detail>.self, forKey: .details) ?? [],
                    checkingSettable: fields.decodeIfPresent([String].self, forKey: .checkingSettable)?.map(NSAccessibility.Attribute.init(rawValue:)) ?? [],
                    offset: fields.decodeIfPresent(Int.self, forKey: .offset) ?? 0, limit: fields.decodeIfPresent(Int.self, forKey: .limit) ?? Self.defaultLimit,
                    maxArrayCount: fields.decodeIfPresent(Int.self, forKey: .maxArrayCount),
                    arrayOffsets: Dictionary(
                        uniqueKeysWithValues: (fields.decodeIfPresent([String: Int].self, forKey: .arrayOffsets) ?? [:]).map { (NSAccessibility.Attribute(rawValue: $0.key), $0.value) }))
            }
    }
}

extension InterfaceQuery { static let protectionAttributes: [NSAccessibility.Attribute] = [.subrole, .containsProtectedContent] }

extension InterfaceQuery.Results.Observation {
    init(_ native: AttributeObservation<Element>) {
        self =
            switch native {
            case .value(let value): .value(value: value)
            case .refused(let answer): .refused(code: answer.rawValue)
            case .null: .null
            case .missing: .missing
            case .unanswered: .unanswered
            case .malformed: .malformed
            }
    }

    init(_ failure: AccessibilityError) {
        self =
            switch failure.cause {
            case .accessibility(let status): .refused(code: status.code.rawValue)
            case .notOpen: .refused(code: AXError.invalidUIElement.rawValue)
            case .missing, .absent: .missing
            case .null: .null
            case .malformed: .malformed
            default: .unanswered
            }
    }

    var value: AttributeValue<Element>? {
        switch self {
        case .value(let value): value
        default: nil
        }
    }

    fileprivate var isAnswered: Bool {
        switch self {
        case .value(.malformed), .value(.unresolved), .value(.truncated), .value(.refused), .value(.null): false
        case .value, .protected: true
        case .refused(let code): code == AXError.noValue.rawValue || code == AXError.attributeUnsupported.rawValue
        default: false
        }
    }

    static func contentProtection(subrole: Self, marking: Self) -> Self? {
        switch (subrole, marking) {
        case (.value(let value), _) where value.text == NSAccessibility.Subrole.secureTextField.rawValue: .protected
        case (_, .value(let value)) where value.flag == true: .protected
        case (.value(let value), _) where value.text?.isEmpty != false: .malformed
        case (_, .value(let value)) where value.flag == nil: .malformed
        case _ where !subrole.isAnswered: subrole
        case _ where !marking.isAnswered: marking
        default: nil
        }
    }

    fileprivate static func metadata(_ attribute: NSAccessibility.Attribute) -> ((AttributeValue<Element>) -> Bool)? {
        switch attribute {
        case .role, .subrole: { $0.text != nil }
        case .enabled, .containsProtectedContent: { $0.flag != nil }
        case .position: { $0.point != nil }
        case .size: { $0.size != nil }
        default: nil
        }
    }

    func guarded(_ attribute: NSAccessibility.Attribute, contentProtection: Self?) -> Self {
        switch (contentProtection, Self.metadata(attribute)) {
        case (nil, _): self
        case (let withheld?, nil): withheld
        case (let withheld?, let accepts?) where value.map(accepts) == false: withheld
        default: self
        }
    }
}

extension InterfaceQuery.Results {
    struct Field<Reference: Hashable & Sendable>: Sendable {
        let name: NSAccessibility.Attribute
        let observation: Observation<Reference>
        let count: Int?
        let offset: Int?
        let nextOffset: Int?
        let error: AccessibilityError?
        let countError: AccessibilityError?
        fileprivate var remaining: Int? { count.map { $0 - (offset ?? 0) } }

        init(_ field: ElementSnapshot<Reference>.Field, limit: Int, protection: Observation<Reference>? = nil) {
            name = field.name
            observation = Observation(field.observation).guarded(field.name, contentProtection: protection)
            let visible = protection == nil ? field : nil
            count = visible?.count
            offset = visible.flatMap { $0.offset > 0 ? $0.offset : nil }
            nextOffset = visible?.nextOffset(requesting: limit)
            error = visible?.error
            countError = visible?.countError
        }

        private init<Original: Hashable & Sendable>(_ field: Field<Original>, observation: Observation<Reference>) {
            (name, self.observation, count, offset, nextOffset, error, countError) = (field.name, observation, field.count, field.offset, field.nextOffset, field.error, field.countError)
        }

        func compactMap<Other: Hashable & Sendable>(_ transform: (Reference) -> Other?) -> Field<Other> { Field<Other>(self, observation: observation.compactMap(transform)) }

        func bind(_ references: [Reference: ElementReference]) -> Attribute {
            Attribute(
                name: name.rawValue, observation: observation.compactMap { references[$0] }, count: count, offset: offset, nextOffset: nextOffset,
                error: error.map { EncodedError(AutomationError($0)) }, countError: countError.map { EncodedError(AutomationError($0)) })
        }
    }
}

extension InterfaceQuery {
    fileprivate struct Match: Sendable {
        let target: Element
        let attributes: [Results.Field<Element>]
        let metadata: ElementMetadata?
        let limits: [TraversalLimit]

        var references: [Element] { attributes.compactMap { $0.observation.value }.flatMap(\.references) }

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

    fileprivate func requireBounds(attributes maximum: Int) throws(AutomationError) {
        let depth =
            switch candidates {
            case .descendants(let depth, _): depth ?? 0
            case .root, .children, .search: 0
            }
        let required = Set(InterfaceQuery.protectionAttributes).union(criteria.tests.flatMap(\.attributes))
        let count = attributes.count + required.subtracting(attributes).count
        switch (depth, offset, limit, count, maxArrayCount ?? 0) {
        case (0..., 0..., 1..., ...maximum, 0...) where !details.contains(.allAttributes) && checkingSettable.count <= maximum && arrayOffsets.values.allSatisfy({ $0 >= 0 }): ()
        default: throw .invalidStep(field: .range, rules: [.invalidQueryBounds(maxProjectedAttributes: maximum)])
        }
    }

    fileprivate func matches(
        under root: SessionElement, in scope: ProcessInstance, via client: AccessibilityClient, budget: Int, handles: Int, startingAt start: SessionElement?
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
                        try read(visit, from: raw, under: root, in: scope, via: client, arrayLimit: arrayLimit, handles: handles)
                    }
                } catch {
                    switch error.cause {
                    case .cancelled: throw error
                    case _ where visit.node == root: throw error
                    default: return nil
                    }
                }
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
            let categories =
                switch keys.isEmpty {
                case true: criteria.searchKeys
                case false: keys
                }
            let exclusive = !keys.isEmpty || visible == true || direction != .next || start != nil || text != nil
            let capacity = min(budget, Int(UInt32.max) - 1)
            let predicate = SearchPredicate(
                keys: categories, direction: direction, start: start?.bound(to: client), limit: capacity + 1, text: text, visibleOnly: visible, immediateDescendantsOnly: immediate)
            do throws(AccessibilityError) {
                return try await root.read(in: scope, via: client) { element throws(AccessibilityError) -> TraversalPlan in
                    try start?.requireCurrent(in: scope)
                    let found = try element.unprotected { () throws(AccessibilityError) in try element.search(predicate) } ?? []
                    try start?.requireCurrent(in: scope)
                    let page = found.prefix(capacity).filter { $0 != root.element && $0 != start?.element }
                    let targets = SessionElement.scoped(page, in: scope)
                    let selected = page.compactMap { targets[$0] }
                    let limits: [(reason: TraversalLimit, reached: Bool)] = [(.nodes, found.count > capacity), (.unavailable, selected.count < page.count)]
                    return TraversalPlan(starts: selected, levels: nil, cuts: OrderedSet(limits.filter(\.reached).map(\.reason)))
                }
            } catch where error.cause == .unsupported {
                return switch (exclusive, immediate) {
                case (true, _): TraversalPlan(starts: [], levels: nil, cuts: [.unavailable])
                case (false, true?): TraversalPlan(starts: [root], levels: 1)
                case (false, _): TraversalPlan(starts: [root], levels: .max, countsBelow: true)
                }
            }
        }
    }

    private func read(
        _ visit: Traversal<SessionElement, InterfaceQuery.Match>.Visit, from element: AXUIElement, under root: SessionElement, in scope: ProcessInstance, via client: AccessibilityClient,
        arrayLimit: Int, handles: Int
    ) throws(AccessibilityError) -> Traversal<SessionElement, InterfaceQuery.Match>.Reading {
        let required = InterfaceQuery.protectionAttributes
        let decoding = AttributeDecoding(arrayLimit: arrayLimit)
        func readProtection() throws(AccessibilityError) -> (batch: AXUIElement.Attributes, protection: InterfaceQuery.Results.Observation<AXElementHandle>?) {
            let read = element.attributes(required, required: Set(required), decoding: decoding)
            return switch Result(catching: read.isProtected) {
            case .success(let withheld): (read, withheld ? .protected : nil)
            case .failure(let error) where error.cause == .cancelled: throw error
            case .failure(let error): (visit.node == root ? try read.answered() : read, .init(error))
            }
        }
        let first = try readProtection()
        let initial = first.protection
        let canRead = { (name: NSAccessibility.Attribute) in initial == nil || InterfaceQuery.Results.Observation<AXElementHandle>.metadata(name) != nil }
        let tests = visit.isCandidate ? criteria.tests : []
        let testedNames = OrderedSet(tests.flatMap(\.attributes))
        let tested = element.attributes(testedNames.elements.filter(canRead), decoding: decoding)
        func observed(_ name: NSAccessibility.Attribute, protection: InterfaceQuery.Results.Observation<AXElementHandle>?) -> InterfaceQuery.Results.Observation<AXElementHandle> {
            InterfaceQuery.Results.Observation<AXElementHandle>(tested.observations[name] ?? .missing).guarded(name, contentProtection: protection)
        }
        let accepts = { (protection: InterfaceQuery.Results.Observation<AXElementHandle>?) in
            tests.allSatisfy { test in test.attributes.compactMap { observed($0, protection: protection).value }.contains(where: test.accepts) }
        }
        let selected = visit.isCandidate && accepts(initial)
        let names = selected ? attributes : []
        let requested = OrderedSet(names).subtracting(testedNames).subtracting(required).elements.filter(canRead)
        let (ordinary, collections) = requested.partitioned { name -> Bool in
            switch arrayOffsets[name] {
            case .some where InterfaceQuery.Results.Observation<AXElementHandle>.metadata(name) == nil && !Element.Names.scalarRelationships.contains(name): true
            default: AXUIElement.isCollection(name)
            }
        }
        let projected = element.attributes(ordinary, decoding: decoding)
        func fetch(_ name: NSAccessibility.Attribute, offset: Int, limit: Int, decoding: AttributeDecoding) throws(AccessibilityError) -> ElementSnapshot<AXElementHandle>.Field {
            let reply = element.observedField(name, offset: offset, limit: limit, until: nil, decoding: decoding)
            return switch (reply.error?.cause, reply.countError?.cause) {
            case (.cancelled?, _), (_, .cancelled?): throw .cancelled
            default: reply
            }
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
            default: nil
            }
        let children: ElementSnapshot<AXElementHandle>.Field? =
            switch (page, prefix, visit.childLimit) {
            case (.failure(let failure)?, nil, let limit?) where [.malformed, .null, .missing].contains(failure.cause):
                try fetch(.children, offset: 0, limit: limit, decoding: AttributeDecoding(arrayLimit: limit))
            default: prefix
            }
        let (metadata, omitted): (ElementMetadata?, Bool) =
            switch selected && initial == nil && (!details.isEmpty || !checkingSettable.isEmpty) {
            case false: (nil, false)
            case true:
                element.snapshotMetadata(
                    for: .init(attributes: [], details: .init(details.map(\.snapshotDetail)), checkingSettable: checkingSettable), from: projected, until: ProcessRequests.deadline, limit: arrayLimit)
            }
        let readsContent = metadata != nil || visit.childLimit != nil || (testedNames.elements + requested).contains { InterfaceQuery.Results.Observation<AXElementHandle>.metadata($0) == nil }
        let (latest, protected) = initial == nil && readsContent ? try readProtection() : first
        let matches = selected && accepts(protected)
        let visible = protected == nil ? metadata : nil
        try AccessibilityError.checkCancellation()
        let fields: [InterfaceQuery.Results.Field<AXElementHandle>] = names.map { name in
            let batch =
                switch name {
                case _ where required.contains(name): latest
                case _ where testedNames.contains(name): tested
                default: projected
                }
            let field = pages[name] ?? .init(name: name, observation: batch.observations[name] ?? .missing, count: decoding.counts[name], error: batch.error(for: name))
            return .init(field, limit: arrayLimit, protection: protected)
        }
        let slots = children?.observation.projected?.list ?? []
        let (successors, truncated, complete): ([AXUIElement], Bool, Bool) =
            switch (page, protected, visit.childLimit) {
            case (.failure(let error)?, _, _) where error.cause == .cancelled: throw error
            case (_, .some, _), (_, _, nil): ([], false, true)
            case (.success(let value)?, nil, _): (value.elements, value.truncated, true)
            case (.failure(let error)?, nil, _) where visit.node == root && slots.isEmpty: throw error
            case (_, nil, let limit?): (slots.prefix(limit).compactMap { $0.element?.element }, (children?.count ?? slots.count) > limit, page == nil)
            }
        let references = fields.lazy.flatMap { $0.observation.value?.references ?? [] }
        let nested = Array(references.map(\.element).filter { $0 != visit.node.element }.uniqued().prefix(handles))
        let projectedHandles = nested.prefix(handles - 1)
        let identities = OrderedSet(successors).union(projectedHandles)
        let scoped = SessionElement.scoped(identities.elements, in: scope)
        let reachable = successors.compactMap { scoped[$0] }
        let available = complete && scoped.count == identities.count && (protected?.isAnswered ?? true)
        let target = visit.node.bound(to: client)
        let related = projectedHandles.compactMap { scoped[$0] }.map { ($0.element, $0.bound(to: client)) }
        let bindings = Dictionary(uniqueKeysWithValues: [(visit.node.element, target)] + related)
        let more = fields.contains { field in field.nextOffset != nil || (field.remaining ?? 0) > arrayLimit }
        let clipped = protected == nil && (decoding.truncated || more || omitted)
        let cuts: [(TraversalLimit, Bool)] = [(.array, clipped), (.results, nested.count == handles)]
        let match: InterfaceQuery.Match? =
            switch matches {
            case true: .init(target: target, attributes: fields.map { field in field.compactMap { bindings[$0.element] } }, metadata: visible, limits: cuts.filter(\.1).map(\.0))
            case false: nil
            }
        let failedTest = testedNames.contains { name in tested.error(for: name) != nil || !observed(name, protection: protected).isAnswered }
        let completeFields = fields.allSatisfy { field in
            switch (field.remaining, field.observation.value?.list) {
            case _ where field.error != nil || field.countError != nil: false
            case (let count?, let page?): page.count == min(arrayLimit, count) && (field.name != .children || page.allSatisfy { $0.element != nil })
            case (let count?, nil) where count > 0: false
            default: field.observation.isAnswered
            }
        }
        return .init(children: reachable, isTruncated: truncated, match: match, isComplete: available && !failedTest && completeFields && visible?.failures.isEmpty != false)
    }
}

struct SessionElement: Hashable, Sendable {
    let element: AXUIElement
    let owner: ProcessInstance
    let receiver: ProcessInstance
}

extension SessionElement {
    init?(_ element: Element) {
        switch element.process {
        case let receiver?: self.init(element: element.rawValue, owner: element.owner ?? receiver, receiver: receiver)
        case nil: return nil
        }
    }

    init?(_ element: AXUIElement, in scope: ProcessInstance) {
        switch element.process.flatMap({ pid in Result { () throws(Errno) in try ProcessInstance(of: pid) }[case: \.success] }) {
        case let owner? where Self.owns(owner, in: scope):
            let pid = element.actualProcess ?? owner.pid
            let receiver =
                switch pid {
                case owner.pid: Optional(owner)
                default: Result(catching: { () throws(Errno) in try ProcessInstance(of: pid) })[case: \.success]
                }
            switch receiver {
            case let receiver?: self.init(element: element, owner: owner, receiver: receiver)
            case nil: return nil
            }
        case .some, nil: return nil
        }
    }

    static func scoped(_ elements: [AXUIElement], in scope: ProcessInstance) -> [AXUIElement: Self] {
        let peers = Dictionary(grouping: elements) { element in [element.process, element.actualProcess] }
        let targets: [Self] = peers.values.flatMap { peers in
            peers.first.flatMap { first in Self(first, in: scope) }.map { first in peers.map { element in Self(element: element, owner: first.owner, receiver: first.receiver) } } ?? []
        }
        return targets.keyed(by: \.element)
    }

    private static func owns(_ owner: ProcessInstance, in scope: ProcessInstance) -> Bool {
        switch owner.pid == scope.pid {
        case true: owner == scope && isLiving(scope)
        case false:
            switch Result(catching: { () throws(Errno) in try ProcessInstance.responsible(for: owner.pid) }) {
            case .success(scope.pid): isLiving(owner) && isLiving(scope)
            default: false
            }
        }
    }

    private static func isLiving(_ process: ProcessInstance) -> Bool { Result { () throws(Errno) in try process.presence() }[case: \.success] == .living }

    func isCurrent(in scope: ProcessInstance) -> Bool {
        element.process == owner.pid && (element.actualProcess ?? owner.pid) == receiver.pid && Self.owns(owner, in: scope) && (receiver == owner || Self.isLiving(receiver))
    }

    func bound(to client: AccessibilityClient) -> Element { Element(element: element, client: client, process: receiver, owner: owner) }

    func read<Value: Sendable>(
        in scope: ProcessInstance, via client: AccessibilityClient, call: AccessibilityCall = .read, timeout: Duration? = nil,
        _ operation: @escaping @Sendable (AXUIElement) throws(AccessibilityError) -> Value
    ) async throws(AccessibilityError) -> Value {
        try await bound(to: client).access(call: call, timeout: timeout) { raw throws(AccessibilityError) in
            try requireCurrent(in: scope)
            let value = try operation(raw)
            switch call {
            case .read: try requireCurrent(in: scope)
            case .action: ()
            }
            return value
        }
    }

    fileprivate func requireCurrent(in scope: ProcessInstance) throws(AccessibilityError) {
        switch isCurrent(in: scope) {
        case true: ()
        case false: throw .noSuchProcess
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AXUIElement {
    func requiredFlag(_ attribute: NSAccessibility.Attribute) throws(AccessibilityError) -> Bool {
        switch try observation(of: attribute).requiredValue(process: process).flag {
        case let flag?: flag
        case nil: throw .malformed
        }
    }
}

extension ApplicationSession {

    // --- [ACTIONS]

    func invoke(_ action: NSAccessibility.Action, on reference: ElementReference) async throws(AutomationError) -> ActionStep.StepOutcome {
        try requireOpen()
        let target = try scopedElement(reference)
        switch open.values.contains(where: { $0.modal && !$0.closed }) {
        case false: ()
        case true:
            let location = try await AutomationError.catching {
                try await target.read(in: instance.process, via: accessibility) { element throws(AccessibilityError) -> (window: CGWindowID?, point: CGPoint?) in
                    let placed = try element.attributes([.window, .activationPoint, .position, .size]).answered()
                    let point = placed.values[.activationPoint]?.point ?? placed.values.frame.map { frame in CGPoint(x: frame.midX, y: frame.midY) }
                    let window: CGWindowID? =
                        switch element.drawingWindow {
                        case (_, let number?): number
                        case (let answer, nil) where answer == .success || answer.isAbsent: try placed.element(.window)?.drawingWindowID
                        case (let answer, nil): throw AccessibilityError(answer, process: element.process)
                        }
                    return (window, point)
                }
            }
            try requireReachable(control: reference, window: location.window, point: location.point)
        }
        let result = try await AutomationError.catching {
            try await target.read(in: instance.process, via: accessibility, call: .action) { element throws(AccessibilityError) -> (enabled: Bool, unsupported: [String]?) in
                switch try element.requiredFlag(.enabled) {
                case false: return (false, nil)
                case true:
                    try AccessibilityError.checkCancellation()
                    let status = element.performAction(action)
                    switch status {
                    case .actionUnsupported: return (true, ((try? element.actions()) ?? []).map(\.rawValue))
                    default:
                        try status.check(process: element.process, call: .action)
                        return (true, nil)
                    }
                }
            }
        }
        return switch (result.enabled, result.unsupported) {
        case (false, _): throw .disabled
        case (true, let offered?): throw .unmatched(SearchError(subject: "action", query: action.rawValue, candidates: offered))
        case (true, nil): ActionStep.StepOutcome(proof: .accepted)
        }
    }

    // --- [QUERIES]

    public func query(_ request: InterfaceQuery) async throws(AutomationError) -> InterfaceQuery.Results {
        try requireOpen()
        let selection: InterfaceQuery.Selection
        switch request {
        case .inspect(let root, let inspection): return try await inspect(inspection, under: root)
        case .parameterized(let root, let attribute): return try await parameterized(attribute, under: root)
        case .select(let query): selection = query
        }
        try selection.requireBounds(attributes: policy.maxProjectedAttributes)
        switch (policy.walkBudget, policy.handleLimit) {
        case (...0, _): return .init(matches: [], visited: 0, limits: [.nodes])
        case (_, ...0): return .init(matches: [], visited: 0, limits: [.results])
        default: break
        }
        let root = try await queryRoot(selection.root)
        try requireOpen()
        let start = try resolveSearchStart(selection.candidates, under: root)
        let found = try await AutomationError.catching {
            try await selection.matches(under: root, in: instance.process, via: accessibility, budget: policy.walkBudget, handles: policy.handleLimit, startingAt: start)
        }
        try requireOpen()
        try AutomationError.catching { try root.requireCurrent(in: instance.process) }
        let identities = OrderedSet(found.matches.map(\.target)).union(found.matches.flatMap(\.references))
        let (references, cuts) = bind(identities)
        let matches = found.matches.compactMap { $0.bindReferences(references) }
        return InterfaceQuery.Results(matches: matches, visited: found.visited, limits: OrderedSet(found.limits).union(cuts).elements)
    }

    func bind(_ identities: OrderedSet<Element>) -> (references: [Element: ElementReference], limits: [TraversalLimit]) {
        let scope = instance.process
        let candidates = identities.compactMap { element in SessionElement(element).map { (element: element, target: $0) } }
        let current = candidates.filter { $0.element.client === accessibility && $0.target.isCurrent(in: scope) }
        let selected = current.prefix(policy.handleLimit)
        let held = Set(elementReferences.liveHandleIDs)
        let (existing, new) = selected.partitioned { _, target in elementReferences.identities[target.element].map(held.contains) != true }
        let references = Dictionary(uniqueKeysWithValues: (existing + new).map { element, target in (element, bind(target)) })
        pruneHandles()
        let limits: [(reason: TraversalLimit, reached: Bool)] = [(.unavailable, current.count < identities.count), (.results, selected.count < current.count)]
        return (references, limits.filter(\.reached).map(\.reason))
    }

    private func resolveSearchStart(_ candidates: InterfaceQuery.Candidates, under root: SessionElement) throws(AutomationError) -> SessionElement? {
        switch candidates {
        case .search(_, _, _, let reference?, _, _):
            let start = try scopedElement(reference)
            return switch start.receiver == root.receiver && start.owner == root.owner {
            case true: start
            case false: throw .outsideClaim
            }
        default: return nil
        }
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
        switch element.flatMap(SessionElement.init) {
        case let target? where target.isCurrent(in: instance.process): target
        default: throw .absent
        }
    }

    private func queryPoint(_ point: CGPoint, in number: CGWindowID?) async throws(AutomationError) -> SessionElement {
        let window: WindowRecord? =
            switch (Float(point.x).isFinite && Float(point.y).isFinite, number) {
            case (false, _): throw .outsideDisplays
            case (true, let number?):
                switch try AutomationError.catching({ try connection.window(id: number, reading: []) }) {
                case let record? where record.bounds.contains(point): record
                case .some: throw AutomationError.outsideWindow
                case nil: throw AutomationError.absent
                }
            case (true, nil): nil
            }
        let source = try window.map { window throws(AutomationError) in try windowApplication(window).bound(to: accessibility) } ?? accessibility.systemWide
        let reached = try await AutomationError.catching { try await source.element(at: point, fallingBackToSystem: window != nil) }
        let hit = try queryTarget(reached)
        switch window {
        case nil: return hit
        case let window?:
            let current = try await AutomationError.catching { try await connection.window(for: hit.bound(to: accessibility), reading: []) }
            return switch current {
            case let record? where window.sameOwner(as: record) && record.bounds == window.bounds && hit.isCurrent(in: instance.process): hit
            default: throw .absent
            }
        }
    }

    private func windowApplication(_ window: WindowRecord) throws(AutomationError) -> SessionElement {
        let application = try AutomationError.catching { try accessibility.application(pid: window.ownerPID) }
        return try queryTarget(application)
    }

    private func queryWindow(_ number: CGWindowID) async throws(AutomationError) -> SessionElement {
        @Sendable func failure<Value>(_ result: Result<Value, AccessibilityError>) -> AccessibilityError? {
            switch result {
            case .failure(let error): error
            case .success: nil
            }
        }
        let records = try AutomationError.catching { try connection.windows(reading: [.title]) }
        let scope = instance.process
        let row =
            switch records[id: number] {
            case let row?: row
            case nil: throw AutomationError.absent
            }
        let app = try windowApplication(row)
        let budget = policy.walkBudget
        let service = accessibility
        let page = try await AutomationError.catching {
            try await app.read(in: scope, via: service) { target throws(AccessibilityError) -> (windows: [SessionElement], failure: AccessibilityError?) in
                let listing = Result { () throws(AccessibilityError) in try target.elements(.windows, limit: budget) }
                try AccessibilityError.checkCancellation()
                let count = Result { () throws(AccessibilityError) in try target.count(of: .windows) }
                let supplementary: [NSAccessibility.Attribute] = [.focusedWindow, .mainWindow]
                let extra = Result { () throws(AccessibilityError) in try target.attributes(supplementary, required: Set(supplementary)).answered() }
                let read = supplementary.map { name in Result { () throws(AccessibilityError) -> AXUIElement? in try extra.get().element(name) } }
                let listed = try? listing.get()
                let windows = OrderedSet(listed?.elements ?? []).union(read.compactMap { try? $0.get() })
                let sampled = Array(windows.prefix(budget))
                let scoped = SessionElement.scoped(sampled, in: scope)
                let error = failure(listing) ?? failure(count) ?? read.firstNonNil(failure)
                let incomplete: AccessibilityError? =
                    switch (listed?.truncated, scoped.count) {
                    case (true?, _): .incomplete(.nodes)
                    case _ where windows.count > budget: .incomplete(.nodes)
                    case (_, ..<sampled.count): .incomplete(.unavailable)
                    case _ where (try? count.get()) != listed?.elements.count: .incomplete(.unavailable)
                    default: nil
                    }
                return (sampled.compactMap { scoped[$0] }, error ?? incomplete)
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
                    switch element.drawingWindow {
                    case (_, number?) where candidate.owner == app.owner || candidate.receiver == app.owner: return (candidate, true)
                    case (_, .some) where fallback && candidate.owner != candidate.receiver && element.drawingWindow(using: records) == number: return (candidate, false)
                    case (let status, nil) where status != .success && !status.isAbsent: throw AccessibilityError(status, process: element.process)
                    case (_, nil) where fallback && candidate.owner == app.owner:
                        let names: [NSAccessibility.Attribute] = [.position, .size, .title]
                        let values = try element.unprotected { () throws(AccessibilityError) in try element.attributes(names, required: Set(names)).answered() }
                        switch (try values?.value(.position), try values?.value(.size)) {
                        case (.point(let point)?, .size(let size)?) where CGRect(origin: point, size: size) != row.bounds: return nil
                        case (.point?, .size?):
                            return switch try values?.value(.title) {
                            case .text(let title)? where title == row.title: (candidate, false)
                            case .text?: nil
                            default: throw .incomplete(.unavailable)
                            }
                        default: throw .incomplete(.unavailable)
                        }
                    default: return nil
                    }
                }
            }
        }
        try requireOpen()
        let matches: [(target: SessionElement, direct: Bool)] = outcomes.compactMap { try? $0.get() }
        let direct = matches.filter(\.direct)
        let candidates = [direct, matches].first { !$0.isEmpty } ?? []
        let match =
            switch (candidates.first, page.failure ?? outcomes.firstNonNil(failure)) {
            case _ where candidates.count > 1: throw AutomationError.unmatched(SearchError(subject: "accessibility window", reason: .ambiguous))
            case (let match?, _) where match.direct: match
            case (_, let error?): throw AutomationError(error)
            case (let match?, nil): match
            case (nil, nil): throw AutomationError.absent
            }
        let current = try AutomationError.catching { try connection.windows(match.direct ? .ids([number]) : .all, reading: [.title]) }
        return switch current[id: number] {
        case let observed? where row.sameOwner(as: observed) && app.isCurrent(in: scope) && match.target.isCurrent(in: scope) && (match.direct || unique(current)): match.target
        default: throw .absent
        }
    }

    func worker(for element: AXUIElement) throws(AutomationError) -> ProcessRequests {
        switch SessionElement(element, in: instance.process) {
        case let target?: try AutomationError.catching { try accessibility.worker(for: target.receiver) }
        case nil: throw .outsideClaim
        }
    }

    // --- [PARAMETERIZED_ATTRIBUTES]

    private func parameterized(_ request: InterfaceQuery.Parameterized, under root: InterfaceQuery.Root) async throws(AutomationError) -> InterfaceQuery.Results {
        switch policy.handleLimit {
        case ...0: return .init(matches: [], visited: 0, limits: [.results])
        default: break
        }
        let target = try await queryRoot(root)
        try requireOpen()
        let client = accessibility
        let process = instance.process
        let element = target.bound(to: client)
        let names = Element.Names()
        let timeout = policy.messagingTimeout
        let maximum = policy.maximumTextRangeLength
        let illegal = AutomationError(.illegalArgument, process: target.receiver)
        func observe<Input: Sendable, Value: Sendable>(
            _ attribute: ParameterizedAttribute<Input, Value>, passing input: Input, projecting: @escaping @Sendable (Value) -> AttributeValue<Element>?
        ) async throws(AutomationError) -> InterfaceQuery.Results.Observation<Element> {
            try await AutomationError.catching {
                try await target.read(in: process, via: client, timeout: timeout) { raw throws(AccessibilityError) in
                    do throws(AccessibilityError) {
                        let observed = try raw.unprotected { () throws(AccessibilityError) in try attribute.observation(passing: input, on: element, projecting: projecting) }
                        return switch observed {
                        case .value(.malformed)?: .malformed
                        case let native?: .init(native)
                        case nil: .protected
                        }
                    } catch where [.malformed, .missing, .null].contains(error.cause) { return .init(error) }
                }
            }
        }
        func read<Value: Sendable>(
            _ attribute: ParameterizedAttribute<Range<Int>, Value>, _ start: Int, _ end: Int, projecting: @escaping @Sendable (Value) -> AttributeValue<Element>
        ) async throws(AutomationError) -> InterfaceQuery.Results.Observation<Element> {
            switch (start, end) {
            case (0..., ..<NSNotFound) where end >= start && end - start <= maximum:
                try await observe(attribute, passing: start..<end) { output in
                    let value = projecting(output)
                    return (value.string?.utf16.count ?? 0) <= end - start ? value : .malformed
                }
            default: throw illegal
            }
        }
        func index(_ attribute: ParameterizedAttribute<Element, Int?>, of reference: ElementReference) async throws(AutomationError) -> InterfaceQuery.Results.Observation<Element> {
            try await observe(attribute, passing: scopedElement(reference).bound(to: client)) { $0.map(AttributeValue<Element>.integer(value:)) }
        }
        @Sendable func range(_ value: Range<Int>) -> AttributeValue<Element>? { value.count <= maximum ? .characterRange(value) : .truncated }
        let observation: InterfaceQuery.Results.Observation<Element> =
            switch request {
            case .stringForRange(let start, let end): try await read(names.stringForRange, start, end, projecting: AttributeValue.text(value:))
            case .boundsForRange(let start, let end): try await read(names.boundsForRange, start, end, projecting: AttributeValue.rect(value:))
            case .attributedStringForRange(let start, let end): try await read(names.attributedStringForRange, start, end, projecting: AttributeValue.attributedText(value:))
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
            case .cellForColumnAndRow(let column, let row) where (0..<NSNotFound).contains(column) && (0..<NSNotFound).contains(row):
                try await observe(names.cellForColumnAndRow, passing: (column: column, row: row)) { .element(id: $0) }
            case .cellForColumnAndRow: throw illegal
            case .indexForChild(let reference): try await index(names.indexForChildUIElement, of: reference)
            case .indexForChildInNavigationOrder(let reference): try await index(names.indexForChildUIElementInNavigationOrder, of: reference)
            case .convertRelativeFrame(let frame): try await observe(names.convertRelativeFrame, passing: frame, projecting: AttributeValue.rect(value:))
            }
        try requireOpen()
        let identities = OrderedSet([element]).union(observation.value?.references ?? [])
        let (references, limits) = bind(identities)
        let reference =
            switch references[element] {
            case let found?: found
            case nil: throw AutomationError.system(.noSuchProcess)
            }
        let result = InterfaceQuery.Results.Parameterized(reference: reference, observation: observation.compactMap { references[$0] })
        return .init(matches: [], visited: 1, limits: limits, parameterized: result)
    }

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
        switch (read, attribute.call) {
        case (nil, _): throw .secureField
        case (let value?, .action): return value
        case (let value?, .read):
            try requireOpen()
            return value
        }
    }

    public func cell(column: Int, row: Int, in table: ElementReference) async throws(AutomationError) -> ElementReference? {
        let related = try await value(of: Element.Names().cellForColumnAndRow, passing: (column: column, row: row), on: table)
        let reference: ElementReference? =
            switch related.flatMap(SessionElement.init) {
            case let cell? where policy.handleLimit > 0 && cell.isCurrent(in: instance.process): bind(cell)
            default: nil
            }
        pruneHandles()
        return reference
    }

    // --- [REFERENCES]

    func bind(_ element: AXUIElement) -> ElementReference? {
        switch policy.handleLimit {
        case 1...: SessionElement(element, in: instance.process).map(bind)
        default: nil
        }
    }

    func bind(_ target: SessionElement) -> ElementReference { .bound(ElementReference.Slot(session: referenceScope, slot: elementReferences.bind(target))) }

    func element(_ reference: ElementReference) throws(AutomationError) -> AXUIElement { try scopedElement(reference).element }

    func scopedElement(_ reference: ElementReference) throws(AutomationError) -> SessionElement {
        let held: SessionElement? =
            switch reference {
            case .bound(let bound) where bound.session == referenceScope: elementReferences.target(in: bound.slot, ownedBy: instance.process)
            case .bound: nil
            case .control(let ref): elementReferences.element(ref).flatMap { element in SessionElement(element, in: instance.process) }
            }
        return switch held {
        case let target?: target
        case nil: throw stale(reference.control)
        }
    }
}
