public import AppKit
internal import Applications
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
public import Encoding
public import Foundation
internal import OrderedCollections
internal import Processes
internal import Search
internal import System
internal import Synchronization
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

    public enum Relation: String, Decodable, Sendable { case root, children, descendants }

    public enum Order: String, Decodable, Sendable { case breadthFirst, depthFirst, native }

    public struct Criteria: Decodable, Sendable {
        let role: String?
        public let identifier: String?
        public let label: String?
        public let value: AttributeValue.Scalar?

        public init(role: NSAccessibility.Role? = nil, identifier: String? = nil, label: String? = nil, value: AttributeValue.Scalar? = nil) {
            (self.role, self.identifier, self.label, self.value) = (role?.rawValue, identifier, label, value)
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

        public enum Limit: String, Encodable, Hashable, Sendable { case nodes, depth, results, unavailable }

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

    public let root: Root
    public let relation: Relation
    public let order: Order
    public let criteria: Criteria
    let attributes: [String]
    public let offset: Int
    public let limit: Int
    public let depth: Int?

    public init(
        root: Root = .application, relation: Relation? = nil, order: Order = .breadthFirst, matching criteria: Criteria = Criteria(),
        attributes: [NSAccessibility.Attribute] = [.role, .identifier, .title], offset: Int = 0, limit: Int = 32, depth: Int? = nil
    ) {
        let defaultRelation: Relation =
            switch root {
            case .application, .window: .descendants
            case .focused, .point, .element: .root
            }
        (self.root, self.relation, self.order, self.criteria) = (root, relation ?? defaultRelation, order, criteria)
        (self.attributes, self.offset, self.limit, self.depth) = (attributes.map(\.rawValue), offset, limit, depth)
    }

    enum CodingKeys: CodingKey { case root, relation, order, matching, attributes, offset, limit, depth }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            root: fields.decodeIfPresent(Root.self, forKey: .root) ?? .application, relation: fields.decodeIfPresent(Relation.self, forKey: .relation),
            order: fields.decodeIfPresent(Order.self, forKey: .order) ?? .breadthFirst, matching: fields.decodeIfPresent(Criteria.self, forKey: .matching) ?? Criteria(),
            attributes: (fields.decodeIfPresent([String].self, forKey: .attributes) ?? [
                NSAccessibility.Attribute.role.rawValue, NSAccessibility.Attribute.identifier.rawValue, NSAccessibility.Attribute.title.rawValue
            ]).map(NSAccessibility.Attribute.init(rawValue:)), offset: fields.decodeIfPresent(Int.self, forKey: .offset) ?? 0, limit: fields.decodeIfPresent(Int.self, forKey: .limit) ?? 32,
            depth: fields.decodeIfPresent(Int.self, forKey: .depth))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InterfaceQuery {
    func find(
        under root: AXUIElement, budget: Int, preparing: @escaping (AXUIElement) -> AXUIElement, cancelled: @escaping () -> Bool
    ) -> (matches: [(element: AXUIElement, attributes: [Results.Attribute])], visited: Int, limits: [Results.Limit]) {
        let metadata: Set<NSAccessibility.Attribute> = [.role, .subrole, .identifier, .title, .description, .help, .enabled, .position, .size]
        let projected = attributes.map(NSAccessibility.Attribute.init(rawValue:))
        let filters: [NSAccessibility.Attribute] =
            [
                criteria.role.map { _ in NSAccessibility.Attribute.role }, criteria.identifier.map { _ in NSAccessibility.Attribute.identifier },
                criteria.value.map { _ in NSAccessibility.Attribute.value }
            ].compactMap(\.self) + (criteria.label == nil ? [] : [.title, .description])
        let asked = Array(OrderedSet(filters + projected))
        let maximum = min(depth ?? budget, relation == .root ? 0 : relation == .children ? 1 : budget)
        let search = relation == .descendants && order == .native && depth == nil ? root.nativeSearch([.anyTypeSearchKey], limit: budget) : nil
        let native = search?.answer == .success
        let pending: [(element: AXUIElement, depth: Int)] = native ? (search?.elements ?? []).map { element in (element, 1) } : [(root, 0)]
        let initial: OrderedSet<Results.Limit> = native && pending.count == budget ? [.nodes] : []
        let start = (pending: pending, next: 0, expanded: [AXUIElement: Int](), seen: Set<AXUIElement>(), hits: 0, visits: 0, limits: initial)
        let journey = sequence(state: start) { state -> (match: (element: AXUIElement, attributes: [Results.Attribute])?, visited: Int, limits: [Results.Limit])? in
            let next = order == .depthFirst ? state.pending.popLast() : state.pending.indices.contains(state.next) ? state.pending[state.next] : nil
            state.next += order == .depthFirst ? 0 : 1
            switch (next, state.visits < budget, state.hits - offset < limit, cancelled()) {
            case (nil, _, _, _): return nil
            case (_, _, _, true): return nil
            case (_, false, _, _):
                state.limits.append(.nodes)
                state.pending.removeAll()
                return (nil, state.visits, Array(state.limits))
            case (_, _, false, _):
                state.limits.append(.results)
                state.pending.removeAll()
                return (nil, state.visits, Array(state.limits))
            case let (node?, true, true, false):
                let node = (element: preparing(node.element), depth: node.depth)
                let remaining = maximum - node.depth
                let expand = remaining > (state.expanded[node.element] ?? -1)
                let first = state.seen.insert(node.element).inserted
                state.visits += 1
                state.expanded[node.element] = max(remaining, state.expanded[node.element] ?? -1)
                let successors: (elements: [AXUIElement], answer: AXError, truncated: Bool)? =
                    switch (relation, remaining > 0, expand) {
                    case (.root, _, _), (_, _, false), (.children, false, true): nil
                    case _ where native: nil
                    case (_, true, true): node.element.elementPage(.children, limit: max(0, budget - state.visits - max(0, state.pending.count - state.next)))
                    case (.descendants, false, true): node.element.elementPage(.children, limit: 0)
                    }
                _ = successors.map { page in
                    let children = page.elements.filter { child in state.expanded[child].map { prior in prior < remaining - 1 } ?? true }.map { child in (child, node.depth + 1) }
                    state.pending.append(contentsOf: order == .depthFirst ? Array(children.reversed()) : children)
                    let cut: Results.Limit? = page.truncated ? remaining == 0 ? .depth : .nodes : nil
                    let unavailable: Results.Limit? = [.success, .noValue, .attributeUnsupported].contains(page.answer) ? nil : .unavailable
                    state.limits.formUnion([cut, unavailable].compactMap(\.self))
                }
                switch (first, relation == .root || node.depth > 0) {
                case (true, true):
                    let subrole: (answer: AXError, value: AttributeValue?)? = asked.allSatisfy(metadata.contains) ? nil : node.element.value(.subrole)
                    let withheld: Results.Observation? =
                        switch (subrole?.answer, subrole?.value?.text) {
                        case (.success, let role?) where role == NSAccessibility.Subrole.secureTextField.rawValue: .protected
                        case (.success, _), (.attributeUnsupported, _), (.noValue, _), (nil, _): nil
                        case (let refusal?, _): .refused(code: refusal.rawValue)
                        }
                    let batch = node.element.attributeBatch(withheld == nil ? asked : asked.filter(metadata.contains))
                    let incomplete = batch.slots.contains { slot in
                        switch (filters.contains(slot.attribute), slot.observation) {
                        case (true, .unanswered), (true, .malformed): true
                        case (true, .refused(let answer)): answer != .noValue && answer != .attributeUnsupported
                        case (_, _): false
                        }
                    }
                    state.limits.formUnion(batch.answer == .success && !incomplete ? [] : [.unavailable])
                    let values = batch.values
                    let matched =
                        (criteria.role.map { role in values[.role]?.text == role } ?? true) && (criteria.identifier.map { identifier in values[.identifier]?.text == identifier } ?? true)
                        && (criteria.label.map { label in [values[.title]?.text, values[.description]?.text].contains(label) } ?? true)
                        && (criteria.value.map { value in values[.value]?.scalar == value } ?? true)
                    let index = state.hits
                    state.hits += matched ? 1 : 0
                    let evidence = Dictionary(batch.slots.map { slot in (slot.attribute, slot.observation) }) { first, _ in first }
                    let valuesRead: [Results.Attribute] =
                        matched && index >= offset
                        ? projected.map { key in
                            let state: Results.Observation =
                                switch evidence[key] {
                                case .value(let value): .value(value: value)
                                case .refused(let answer): .refused(code: answer.rawValue)
                                case .unanswered: .unanswered
                                case .malformed: .malformed
                                case nil: withheld ?? .malformed
                                }
                            return Results.Attribute(name: key.rawValue, observation: state)
                        } : []
                    return (matched && index >= offset ? (node.element, valuesRead) : nil, state.visits, Array(state.limits))
                case (_, _): return (nil, state.visits, Array(state.limits))
                }
            }
        }
        return journey.reduce(into: (matches: [], visited: 0, limits: Array(initial))) { result, visit in
            _ = visit.match.map { match in result.matches.append(match) }
            (result.visited, result.limits) = (visit.visited, visit.limits)
        }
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

    public func actions(for reference: ElementReference) async throws(DomainError<AutomationReason>) -> [InterfaceAction] {
        try requireOpen()
        let target = try element(reference)
        let worker = try worker(for: target)
        let read = await worker.access(target) { element throws(DomainError<WindowServerReason>) in
            let offered = element.actions()
            switch offered.answer {
            case .success:
                let descriptions = element.actionDescriptions(for: offered.actions)
                return offered.actions.map { action in InterfaceAction(identifier: action.rawValue, label: descriptions[action]) }
            case .actionUnsupported, .noValue: return []
            default: throw .init(offered.answer, subject: "AX actions", process: element.process)
            }
        }
        try requireOpen()
        return try DomainError<AutomationReason>.catching { try read.value(for: instance.process.pid) }
    }

    func invoke(_ action: NSAccessibility.Action, on reference: ElementReference) async throws(DomainError<AutomationReason>) -> ActionStep.StepOutcome {
        try requireOpen()
        let target = try element(reference)
        let worker = try worker(for: target)
        let read = await worker.access(target) { element -> (status: AXError, available: [String], disabled: Bool) in
            let enabled: (answer: AXError, value: AttributeValue?) = element.value(.enabled)
            let allowed = enabled.value?.bool != false
            let status = allowed ? element.performAction(action) : .actionUnsupported
            return (status, status == .actionUnsupported && allowed ? element.actions().actions.map(\.rawValue) : [], !allowed)
        }
        let result = try DomainError<AutomationReason>.catching { try read.value(for: instance.process.pid) }
        return switch (result.status, result.disabled) {
        case (.success, _): ActionStep.StepOutcome(proof: .accepted)
        case (_, true): throw .init(subject: action.rawValue, reason: .disabled)
        case (.actionUnsupported, false): throw .init(subject: action.rawValue, reason: .unmatched(SearchError(subject: "action", query: action.rawValue, candidates: result.available)))
        case (let refused, false): throw .init(refused, subject: action.rawValue, process: instance.process, call: .action)
        }
    }

    // --- [QUERY]

    public func query(_ request: InterfaceQuery) async throws(DomainError<AutomationReason>) -> InterfaceQuery.Results {
        try requireOpen()
        switch (request.offset, request.limit, request.depth ?? 0, policy.walkBudget, policy.handleLimit, request.attributes.count) {
        case (0..., 1..., 0..., 1..., 1..., ...64): break
        default:
            throw .init(
                subject: "interface query", reason: .invalidStep(field: .range, rules: ["offset and depth must be nonnegative, limit must be positive, and at most 64 attributes can be projected"]))
        }
        let root = try await queryRoot(request.root)
        let worker = try worker(for: root)
        let budget = min(policy.walkBudget, policy.handleLimit)
        let cancelled = Atomic(false)
        let read = await withTaskCancellationHandler {
            await worker.access(root) { target in request.find(under: target, budget: budget, preparing: worker.timed, cancelled: { cancelled.load(ordering: .acquiring) }) }
        } onCancel: {
            cancelled.store(true, ordering: .releasing)
        }
        try requireOpen()
        let found = try DomainError<AutomationReason>.catching { try read.value(for: instance.process.pid) }
        let matched = found.matches.compactMap { match in bind(match.element).map { held in InterfaceQuery.Results.Match(reference: held, attributes: match.attributes) } }
        pruneHandles()
        let limits = matched.count == found.matches.count ? found.limits : Array(OrderedSet(found.limits + [.unavailable]))
        return InterfaceQuery.Results(matches: matched, visited: found.visited, limits: limits)
    }

    func worker(for element: AXUIElement) throws(DomainError<AutomationReason>) -> ProcessAXWorker<ContinuousClock> {
        let pid = element.process.flatMap { pid in pid > 0 ? pid : nil } ?? instance.process.pid
        return try DomainError<AutomationReason>.catching { try axWorkers.worker(for: pid) }
    }

    private func queryRoot(_ root: InterfaceQuery.Root) async throws(DomainError<AutomationReason>) -> AXUIElement {
        let absent = DomainError<AutomationReason>(subject: "interface query root of \(instance.displayName)", reason: .absent)
        let app = applicationElement
        let worker = try worker(for: app)
        let reached: AXUIElement? =
            switch root {
            case .application: app
            case .focused:
                try await DomainError<AutomationReason>.catching {
                    try await worker.access(app) { target throws(DomainError<WindowServerReason>) in
                        let read = target.rawAttribute(.focusedUIElement)
                        return switch read.answer {
                        case .success: read.value.flatMap(AXUIElement.decode)
                        case .noValue, .attributeUnsupported: nil
                        case let refused: throw .init(refused, subject: "focused element", process: target.process)
                        }
                    }.value(for: instance.process.pid)
                }
            case .point(let point):
                try await DomainError<AutomationReason>.catching {
                    try await worker.access(app) { target throws(DomainError<WindowServerReason>) in
                        switch (Float(point.x).isFinite, Float(point.y).isFinite) {
                        case (true, true):
                            var hit: AXUIElement?
                            let answer = unsafe AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit)
                            switch answer {
                            case .success: return hit
                            case .noValue: return nil
                            default: throw .init(answer, subject: "element at \(point)", process: target.process)
                            }
                        case (_, _): throw .init(subject: "element at \(point)", reason: .absent)
                        }
                    }.value(for: instance.process.pid)
                }
            case .element(let ref): try element(ref)
            case .window(let number): try await queryWindow(number, missing: absent)
            }
        return switch reached {
        case let element? where owns(element): element
        case .some, nil: throw absent
        }
    }

    private func queryWindow(_ number: CGWindowID, missing: DomainError<AutomationReason>) async throws(DomainError<AutomationReason>) -> AXUIElement {
        let records = connection.windows(reading: [.title])
        let row: WindowRecord =
            switch records.first(where: { record in record.id == number }) {
            case let record? where record.ownerPID == instance.process.pid || owns(AXUIElementCreateApplication(record.ownerPID)): record
            case .some, nil: throw missing
            }
        let app = AXUIElementCreateApplication(row.ownerPID)
        let worker = try worker(for: app)
        let budget = policy.walkBudget
        let uniqueSignature = row.title != nil && records.count(where: { record in record.bounds == row.bounds && record.title == row.title && record.ownerPID == row.ownerPID }) == 1
        let read = await worker.access(app) { target throws(DomainError<WindowServerReason>) -> [(element: AXUIElement, direct: Bool)] in
            let page = target.elementPage(.windows, limit: budget)
            return switch page.answer {
            case .success:
                page.elements.compactMap { element -> (element: AXUIElement, direct: Bool)? in
                    let element = worker.timed(element)
                    return switch element.drawingWindowID {
                    case let direct? where direct == number: (element, true)
                    case nil where !page.truncated && uniqueSignature: element.frame == row.bounds && element.attributes([.title]).values[.title]?.text == row.title ? (element, false) : nil
                    case .some, nil: nil
                    }
                }
            case .noValue, .attributeUnsupported: []
            case let refused: throw .init(refused, subject: "window \(number)", process: row.ownerPID)
            }
        }
        let matches = try DomainError<AutomationReason>.catching { try read.value(for: row.ownerPID) }
        let direct = matches.filter(\.direct)
        let candidates = direct.isEmpty ? matches : direct
        return switch (candidates.count, connection.window(id: number)?.ownerPID) {
        case (1, let owner?) where owner == row.ownerPID: candidates[0].element
        case (2..., _): throw .init(subject: "window \(number)", reason: .unmatched(SearchError(subject: "accessibility window", reason: .ambiguous)))
        case (_, _): throw missing
        }
    }

    // --- [BINDINGS]

    func owns(_ element: AXUIElement) -> Bool {
        let process = instance.process
        return switch (element.process, process.hasExited) {
        case (let owner?, false) where owner == process.pid: true
        case let (pid?, false) where pid > 0: (try? ProcessResponsibility.responsible(for: pid)) == process.pid
        case (_, _): false
        }
    }

    func bind(_ element: AXUIElement) -> ElementReference? {
        let pid = owns(element) ? element.actualProcess ?? element.process : nil
        let generation = pid.flatMap { pid in try? ProcessInstance(of: pid) }
        return generation.map { process in
            switch handleStore.table[element].flatMap({ id in handleStore.liveReferences[id] }) {
            case let previous? where previous != process: handleStore.forget(element)
            case .some, nil: break
            }
            let id = intern(element)
            handleStore.liveReferences[id] = nil
            handleStore.liveReferences[id] = process
            handleStore.liveReferences.removeFirst(max(0, handleStore.liveReferences.count - policy.handleLimit))
            return ElementReference(session: referenceScope, slot: id.rawValue)
        }
    }

    func element(_ reference: ElementReference) throws(DomainError<AutomationReason>) -> AXUIElement {
        let id = AccessibilityElement.ID(rawValue: reference.slot)
        return switch (reference.session == referenceScope && handleStore.liveReferences[id]?.hasExited == false ? handleStore.handles[id] : nil) {
        case let element? where owns(element): element
        case .some, nil: throw stale(reference.binding)
        }
    }
}
