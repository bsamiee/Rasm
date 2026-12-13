public import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
public import Encoding
public import Foundation
internal import OrderedCollections
internal import Processes
internal import Search
internal import System
internal import Tagged
public import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

public struct ElementReference: Codable, Hashable, Sendable {
    let session: UUID
    let slot: Int

    var binding: Int { ~slot }
}

public struct InterfaceAction: Encodable, Sendable {
    public let identifier: String
    public let label: String?

    public var action: NSAccessibility.Action { NSAccessibility.Action(rawValue: identifier) }
}

public struct InterfaceQuery: Decodable, Sendable {
    @TaggedDecodable public enum Root: Sendable {
        case application
        case window(id: CGWindowID)
        case focused
        case point(at: CGPoint)
        case element(ref: ElementReference)
    }

    public enum Relation: String, Decodable, Sendable {
        case root
        case children
        case descendants
    }

    public enum Order: String, Decodable, Sendable {
        case breadthFirst
        case depthFirst
        case native
    }

    public struct Criteria: Decodable, Sendable {
        private enum CodingKeys: CodingKey {
            case role
            case identifier
            case label
            case value
        }

        public let role: NSAccessibility.Role?
        public let identifier: String?
        public let label: String?
        public let value: AttributeValue.Scalar?

        public init(role: NSAccessibility.Role? = nil, identifier: String? = nil, label: String? = nil, value: AttributeValue.Scalar? = nil) {
            (self.role, self.identifier, self.label, self.value) = (role, identifier, label, value)
        }

        public init(from decoder: any Decoder) throws(DecodingError) {
            self = try DecodingError.converting(at: decoder.codingPath) {
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                return try Self(
                    role: fields.decodeIfPresent(String.self, forKey: .role).map(NSAccessibility.Role.init(rawValue:)), identifier: fields.decodeIfPresent(String.self, forKey: .identifier),
                    label: fields.decodeIfPresent(String.self, forKey: .label), value: fields.decodeIfPresent(AttributeValue.Scalar.self, forKey: .value))
            }
        }
    }

    public struct Results: Encodable, Sendable {
        @TaggedEncodable public enum Observation: Sendable {
            case value(value: AttributeValue)
            case refused(code: Int32)
            case unanswered
            case malformed
            case protected
        }

        public enum Limit: String, Encodable, Hashable, Sendable {
            case nodes
            case depth
            case results
            case unavailable
        }

        public struct Attribute: Encodable, Sendable {
            public let name: String
            public let observation: Observation
        }

        public struct Match: Encodable, Sendable {
            public let reference: ElementReference
            public let attributes: [Attribute]
        }

        public let matches: [Match]
        public let visited: Int
        public let limits: [Limit]
    }

    public static let defaultLimit = 32

    public let root: Root
    public let relation: Relation
    public let order: Order
    public let criteria: Criteria
    public let attributes: [NSAccessibility.Attribute]
    public let offset: Int
    public let limit: Int
    public let depth: Int?

    public init(
        root: Root = .application, relation: Relation? = nil, order: Order = .breadthFirst, matching criteria: Criteria = Criteria(),
        attributes: [NSAccessibility.Attribute] = [.role, .identifier, .title], offset: Int = 0, limit: Int = defaultLimit, depth: Int? = nil
    ) {
        let defaultRelation: Relation =
            switch root {
            case .application, .window: .descendants
            case .focused, .point, .element: .root
            }
        (self.root, self.relation, self.order, self.criteria) = (root, relation ?? defaultRelation, order, criteria)
        (self.attributes, self.offset, self.limit, self.depth) = (attributes, offset, limit, depth)
    }

    enum CodingKeys: CodingKey {
        case root
        case relation
        case order
        case matching
        case attributes
        case offset
        case limit
        case depth
    }

    public init(from decoder: any Decoder) throws(DecodingError) {
        self = try DecodingError.converting(at: decoder.codingPath) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            return try Self(
                root: fields.decodeIfPresent(Root.self, forKey: .root) ?? .application, relation: fields.decodeIfPresent(Relation.self, forKey: .relation),
                order: fields.decodeIfPresent(Order.self, forKey: .order) ?? .breadthFirst, matching: fields.decodeIfPresent(Criteria.self, forKey: .matching) ?? Criteria(),
                attributes: fields.decodeIfPresent([String].self, forKey: .attributes)?.map(NSAccessibility.Attribute.init(rawValue:)) ?? [.role, .identifier, .title],
                offset: fields.decodeIfPresent(Int.self, forKey: .offset) ?? 0, limit: fields.decodeIfPresent(Int.self, forKey: .limit) ?? Self.defaultLimit,
                depth: fields.decodeIfPresent(Int.self, forKey: .depth))
        }
    }
}

struct ScopedQueryElement: Sendable {
    let element: AXUIElement
    let owner: ProcessInstance
    let receiver: ProcessInstance

    init?(_ element: AXUIElement, in scope: ProcessInstance) {
        switch element.process.flatMap({ pid in Result { () throws(Errno) in try ProcessInstance(of: pid) }[case: \.success] }) {
        case let owner? where Self.owns(owner, in: scope):
            let pid = element.actualProcess ?? owner.pid
            switch pid == owner.pid ? owner : Result(catching: { () throws(Errno) in try ProcessInstance(of: pid) })[case: \.success] {
            case let receiver?: (self.element, self.owner, self.receiver) = (element, owner, receiver)
            case nil: return nil
            }
        case .some, nil: return nil
        }
    }

    private static func isLiving(_ process: ProcessInstance) -> Bool { Result { () throws(Errno) in try process.presence() }[case: \.success] == .living }

    private static func owns(_ owner: ProcessInstance, in scope: ProcessInstance) -> Bool {
        owner.pid == scope.pid
            ? owner == scope && isLiving(scope)
            : Result { () throws(Errno) in try ProcessResponsibility.responsible(for: owner.pid) }[case: \.success] == scope.pid && isLiving(owner) && isLiving(scope)
    }

    private func validate(in scope: ProcessInstance) throws(WindowServerError) {
        switch element.actualProcess ?? owner.pid {
        case receiver.pid where Self.owns(owner, in: scope) && (receiver == owner || Self.isLiving(receiver)): return
        default: throw .init(.noSuchProcess)
        }
    }

    func read<Value: Sendable>(
        in scope: ProcessInstance, via workers: ProcessAXWorkerPool, _ operation: @escaping @Sendable (AXUIElement) throws(WindowServerError) -> Value
    ) async throws(WindowServerError) -> Value {
        let worker = try workers.worker(for: receiver.pid)
        return try await worker.perform { () throws(WindowServerError) -> Value in
            try validate(in: scope)
            let value = try operation(worker.timed(element))
            try validate(in: scope)
            return value
        }.get()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InterfaceQuery {
    fileprivate func find(
        under root: ScopedQueryElement, in scope: ProcessInstance, via workers: ProcessAXWorkerPool, budget: Int
    ) async throws(WindowServerError) -> (matches: [(target: ScopedQueryElement, attributes: [Results.Attribute])], visited: Int, limits: [Results.Limit]) {
        let filters: [NSAccessibility.Attribute] =
            [
                criteria.role.map { _ in NSAccessibility.Attribute.role }, criteria.identifier.map { _ in NSAccessibility.Attribute.identifier },
                criteria.value.map { _ in NSAccessibility.Attribute.value }
            ].compactMap(\.self) + (criteria.label == nil ? [] : [.title, .description])
        let asked = Array(OrderedSet(filters + attributes))
        let maximum = min(depth ?? budget, relation == .root ? 0 : relation == .children ? 1 : budget)
        let search: (answer: AXError, elements: [AXUIElement])? =
            switch (relation, order, depth) {
            case (.descendants, .native, nil): try await root.read(in: scope, via: workers) { element in element.nativeSearch([.anyTypeSearchKey], limit: budget) }
            default: nil
            }
        let native = search?.answer == .success
        var pending: [(element: AXUIElement, depth: Int)] = native ? (search?.elements ?? []).map { element in (element, 1) } : [(root.element, 0)]
        var limits: OrderedSet<Results.Limit> =
            switch search?.answer {
            case .success where pending.count == budget: [.nodes]
            case .success, .parameterizedAttributeUnsupported, .notImplemented, .noValue, nil: []
            case .some: [.unavailable]
            }
        var expanded: [AXUIElement: Int] = [:]
        var matches: [(target: ScopedQueryElement, attributes: [Results.Attribute])] = []
        var cursor = 0
        var hits = 0
        var visited = 0
        var failure: WindowServerError?
        _ = await (0..<budget).async.first { scanned in
            let next = order == .depthFirst ? pending.popLast() : pending.indices.contains(cursor) ? pending[cursor] : nil
            cursor += order == .depthFirst ? 0 : 1
            switch next {
            case nil: return true
            case .some where Task.isCancelled: return true
            case let node?:
                let target = node.depth == 0 ? root : ScopedQueryElement(node.element, in: scope)
                switch target {
                case nil:
                    limits.append(.unavailable)
                    return false
                case .some where hits - offset >= limit:
                    limits.append(.results)
                    return true
                case let target?:
                    let remaining = maximum - node.depth
                    let prior = expanded[node.element]
                    let capacity = budget - scanned - 1
                    let childLimit: Int? =
                        switch (relation, remaining) {
                        case (.root, _): nil
                        case _ where native || remaining <= (prior ?? -1): nil
                        case (_, 1...): order == .depthFirst ? capacity : max(0, capacity - (pending.count - cursor))
                        case (.children, _) where node.depth > 0: nil
                        default: 0
                        }
                    let projecting = prior == nil && (relation == .root || node.depth > 0)
                    let read = await Result { () async throws(WindowServerError) in
                        try await target.read(in: scope, via: workers) { element in
                            (childLimit.map { count in element.elementPage(.children, limit: count) }, projecting ? projection(of: element, asking: asked, filtering: filters) : nil)
                        }
                    }
                    switch read {
                    case .failure(let rejected) where node.depth == 0:
                        failure = rejected
                        return true
                    case .failure: limits.append(.unavailable)
                    case .success((let successors, let projected)):
                        visited += 1
                        expanded[node.element] = max(remaining, prior ?? -1)
                        switch successors {
                        case let page?:
                            let children = page.elements.filter { child in expanded[child].map { prior in prior < remaining - 1 } ?? true }.map { child in (child, node.depth + 1) }
                            pending.append(contentsOf: order == .depthFirst ? Array(children.reversed()) : children)
                            let excess = order == .depthFirst ? max(0, pending.count - capacity) : 0
                            pending.removeFirst(excess)
                            let cut: Results.Limit? = page.truncated || excess > 0 ? remaining == 0 ? .depth : .nodes : nil
                            let unavailable: Results.Limit? = [.success, .noValue, .attributeUnsupported].contains(page.answer) ? nil : .unavailable
                            limits.formUnion([cut, unavailable].compactMap(\.self))
                        case nil: ()
                        }
                        limits.formUnion(projected?.unavailable == true ? [.unavailable] : [])
                        let match: (ScopedQueryElement, [Results.Attribute])? = projected?.attributes.flatMap { values in
                            defer { hits += 1 }
                            return hits >= offset ? (target, values) : nil
                        }
                        switch match {
                        case let accepted?: matches.append(accepted)
                        case nil: ()
                        }
                    }
                    return false
                }
            }
        }
        return switch failure {
        case let failure?: throw failure
        case nil: (matches, visited, Array(limits))
        }
    }

    private func projection(of element: AXUIElement, asking asked: [NSAccessibility.Attribute], filtering filters: [NSAccessibility.Attribute]) -> (attributes: [Results.Attribute]?, unavailable: Bool)
    {
        let metadata: Set<NSAccessibility.Attribute> = [.role, .subrole, .identifier, .title, .description, .help, .enabled, .position, .size]
        let subrole: (answer: AXError, value: AttributeValue?)? = asked.allSatisfy(metadata.contains) ? nil : element.value(.subrole)
        let withheld: Results.Observation? =
            switch (subrole?.answer, subrole?.value?.text) {
            case (.success, let role?) where role == NSAccessibility.Subrole.secureTextField.rawValue: .protected
            case (.success, nil): .malformed
            case (.success, .some), (.attributeUnsupported, _), (.noValue, _), (nil, _): nil
            case (let refusal?, _): .refused(code: refusal.rawValue)
            }
        let batch = element.attributeBatch(withheld == nil ? asked : asked.filter(metadata.contains))
        let incomplete =
            withheld != nil && filters.contains { key in !metadata.contains(key) }
            || batch.slots.contains { slot in
                switch (filters.contains(slot.attribute), slot.observation) {
                case (true, .unanswered), (true, .malformed): true
                case (true, .refused(let answer)): answer != .noValue && answer != .attributeUnsupported
                case (_, _): false
                }
            }
        let values = batch.values
        let matched =
            (criteria.role.map { role in values[.role]?.text == role.rawValue } ?? true) && (criteria.identifier.map { identifier in values[.identifier]?.text == identifier } ?? true)
            && (criteria.label.map { label in [values[.title]?.text, values[.description]?.text].contains(label) } ?? true) && (criteria.value.map { value in values[.value]?.scalar == value } ?? true)
        let evidence = Dictionary(batch.slots.map { slot in (slot.attribute, slot.observation) }) { first, _ in first }
        let projected: [Results.Attribute]? =
            matched
            ? attributes.map { key in
                let state: Results.Observation =
                    switch evidence[key] {
                    case .value(let value): .value(value: value)
                    case .refused(let answer): .refused(code: answer.rawValue)
                    case .unanswered: .unanswered
                    case .malformed: .malformed
                    case nil: withheld ?? .malformed
                    }
                return Results.Attribute(name: key.rawValue, observation: state)
            } : nil
        return (projected, batch.answer != .success || incomplete)
    }
}

extension AXUIElement {
    func elementPage(_ attribute: NSAccessibility.Attribute, limit: Int) -> (elements: [AXUIElement], answer: AXError, truncated: Bool) {
        let counted = valueCount(attribute)
        switch (counted.answer, min(limit, counted.count)) {
        case (.success, 1...):
            var values: CFArray?
            let status = unsafe AXUIElementCopyAttributeValues(self, attribute.rawValue as CFString, 0, min(limit, counted.count), &values)
            return (Self.listed(values), status, counted.count > limit)
        case (.success, _): return ([], .success, counted.count > limit)
        case (let refused, _): return ([], refused, false)
        }
    }
}

extension ApplicationSession {
    // --- [ACTIONS]

    public func actions(for reference: ElementReference) async throws(AutomationError) -> [InterfaceAction] {
        try requireOpen()
        let target = try scopedElement(reference)
        let read = try await AutomationError.catching(as: AutomationError.Reason.init) { () async throws(WindowServerError) in
            try await target.read(in: instance.process, via: axWorkers) { element throws(WindowServerError) -> [InterfaceAction] in
                let offered = element.actions()
                switch offered.answer {
                case .success:
                    let descriptions = element.actionDescriptions(for: offered.actions)
                    return offered.actions.map { action in InterfaceAction(identifier: action.rawValue, label: descriptions[action]) }
                case .actionUnsupported, .noValue: return []
                default: throw .init(offered.answer, process: element.process)
                }
            }
        }
        try requireOpen()
        return read
    }

    func invoke(_ action: NSAccessibility.Action, on reference: ElementReference) async throws(AutomationError) -> ActionStep.StepOutcome {
        try requireOpen()
        let target = try scopedElement(reference)
        let result = try await AutomationError.catching(as: AutomationError.Reason.init) { () async throws(WindowServerError) in
            try await target.read(in: instance.process, via: axWorkers) { element -> (status: AXError, available: [String], disabled: Bool) in
                let enabled: (answer: AXError, value: AttributeValue?) = element.value(.enabled)
                let allowed = enabled.value?.bool != false
                let status = allowed ? element.performAction(action) : .actionUnsupported
                return (status, status == .actionUnsupported && allowed ? element.actions().actions.map(\.rawValue) : [], !allowed)
            }
        }
        return switch (result.status, result.disabled) {
        case (.success, _): ActionStep.StepOutcome(proof: .accepted)
        case (_, true): throw .init(.disabled)
        case (.actionUnsupported, false): throw .init(.unmatched(SearchError(subject: "action", query: action.rawValue, candidates: result.available)))
        case (let refused, false): throw .init(refused, process: instance.process, call: .action)
        }
    }

    // --- [QUERY]

    public func query(_ request: InterfaceQuery) async throws(AutomationError) -> InterfaceQuery.Results {
        try requireOpen()
        let attributeLimit = policy.maxProjectedAttributes
        switch (request.offset, request.limit, request.depth ?? 0, policy.walkBudget, policy.handleLimit, request.attributes.count) {
        case (0..., 1..., 0..., 1..., 1..., ...attributeLimit): ()
        default: throw .init(.invalidStep(field: .range, rules: [.invalidQueryBounds(maxProjectedAttributes: attributeLimit)]))
        }
        let root = try await queryRoot(request.root)
        let budget = min(policy.walkBudget, policy.handleLimit)
        let found = try await AutomationError.catching(as: AutomationError.Reason.init) { () async throws(WindowServerError) in
            try await request.find(under: root, in: instance.process, via: axWorkers, budget: budget)
        }
        try requireOpen()
        let matched = found.matches.map { match in InterfaceQuery.Results.Match(reference: bind(match.target), attributes: match.attributes) }
        pruneHandles()
        return InterfaceQuery.Results(matches: matched, visited: found.visited, limits: found.limits)
    }

    func worker(for element: AXUIElement) throws(AutomationError) -> ProcessAXWorker<ContinuousClock> {
        let pid = element.process.flatMap { pid in pid > 0 ? pid : nil } ?? instance.process.pid
        return try AutomationError.catching(as: AutomationError.Reason.init) { () throws(WindowServerError) in try axWorkers.worker(for: pid) }
    }

    private func queryRoot(_ root: InterfaceQuery.Root) async throws(AutomationError) -> ScopedQueryElement {
        let absent = AutomationError(.absent)
        let scope = instance.process
        let reached: AXUIElement?
        switch root {
        case .element(let ref): return try scopedElement(ref)
        case .window(let number): return try await queryWindow(number, missing: absent)
        case .application: reached = applicationElement
        case .focused, .point:
            let app =
                switch ScopedQueryElement(applicationElement, in: scope) {
                case let app?: app
                case nil: throw absent
                }
            reached = try await AutomationError.catching(as: AutomationError.Reason.init) { () async throws(WindowServerError) in
                try await app.read(in: scope, via: axWorkers) { target throws(WindowServerError) -> AXUIElement? in
                    switch root {
                    case .focused:
                        let read = target.rawAttribute(.focusedUIElement)
                        return switch read.answer {
                        case .success: read.value.flatMap(AXUIElement.decode)
                        case .noValue, .attributeUnsupported: nil
                        case let refused: throw .init(refused, process: target.process)
                        }
                    case .point(let point):
                        switch (Float(point.x).isFinite, Float(point.y).isFinite) {
                        case (true, true):
                            var hit: AXUIElement?
                            let answer = unsafe AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit)
                            switch answer {
                            case .success: return hit
                            case .noValue: return nil
                            default: throw .init(answer, process: target.process)
                            }
                        case (_, _): throw .init(.absent)
                        }
                    case .application, .element, .window: return nil
                    }
                }
            }
        }
        return switch reached.flatMap({ element in ScopedQueryElement(element, in: scope) }) {
        case let target?: target
        case nil: throw absent
        }
    }

    private func queryWindow(_ number: CGWindowID, missing: AutomationError) async throws(AutomationError) -> ScopedQueryElement {
        let records = connection.windows(reading: [.title])
        let scope = instance.process
        let selection: (row: WindowRecord, app: ScopedQueryElement) =
            switch records.first(where: { record in record.id == number }).flatMap({ row in ScopedQueryElement(AXUIElementCreateApplication(row.ownerPID), in: scope).map { (row, $0) } }) {
            case let selected?: selected
            case nil: throw missing
            }
        let (row, app) = selection
        let budget = policy.walkBudget
        let uniqueSignature = row.title != nil && records.count(where: { record in record.bounds == row.bounds && record.title == row.title && record.ownerPID == row.ownerPID }) == 1
        let page = try await AutomationError.catching(as: AutomationError.Reason.init) { () async throws(WindowServerError) in
            try await app.read(in: scope, via: axWorkers) { target throws(WindowServerError) in
                let page = target.elementPage(.windows, limit: budget)
                return switch page.answer {
                case .success, .noValue, .attributeUnsupported: page
                case let refused: throw .init(refused, process: row.ownerPID)
                }
            }
        }
        let workers = axWorkers
        let windows = page.answer == .success ? page.elements : []
        let candidatesInScope = windows.prefix(while: { _ in !Task.isCancelled }).compactMap { ScopedQueryElement($0, in: scope) }
        let fallback = !page.truncated && uniqueSignature
        let matches = await Array(
            candidatesInScope.async.prefix(while: { @Sendable _ in !Task.isCancelled }).compactMap { @Sendable candidate -> (target: ScopedQueryElement, direct: Bool)? in
                switch await Result(catching: { () async throws(WindowServerError) in
                    try await candidate.read(in: scope, via: workers) { element -> (target: ScopedQueryElement, direct: Bool)? in
                        switch element.drawingWindowID {
                        case let direct? where direct == number: (candidate, true)
                        case nil where fallback: element.frame == row.bounds && element.attributes([.title]).values[.title]?.text == row.title ? (candidate, false) : nil
                        case .some, nil: nil
                        }
                    }
                }) {
                case .success(let matched): matched
                case .failure: nil
                }
            })
        try requireOpen()
        let direct = matches.filter(\.direct)
        let candidates = direct.isEmpty ? matches : direct
        return switch (candidates.count, connection.window(id: number)?.ownerPID) {
        case (1, let owner?) where owner == row.ownerPID && Result(catching: { () throws(Errno) in try app.owner.presence() })[case: \.success] == .living: candidates[0].target
        case (2..., _): throw .init(.unmatched(SearchError(subject: "accessibility window", reason: .ambiguous)))
        case (_, _): throw missing
        }
    }

    // --- [BINDINGS]

    func bind(_ element: AXUIElement) -> ElementReference? { (policy.handleLimit > 0 ? ScopedQueryElement(element, in: instance.process) : nil).map(bind) }

    private func bind(_ target: ScopedQueryElement) -> ElementReference { ElementReference(session: referenceScope, slot: handleStore.bind(target, limiting: policy.handleLimit)) }

    func element(_ reference: ElementReference) throws(AutomationError) -> AXUIElement { try scopedElement(reference).element }

    func validate(_ targets: [ElementReference]) throws(AutomationError) { _ = try targets.map { target throws(AutomationError) in try scopedElement(target) } }

    func scopedElement(_ reference: ElementReference) throws(AutomationError) -> ScopedQueryElement {
        switch reference.session == referenceScope ? handleStore.target(in: reference.slot, ownedBy: instance.process) : nil {
        case let target?: target
        case nil: throw stale(reference.binding)
        }
    }
}
