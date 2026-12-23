public import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import CasePathsCore
internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
internal import Encoding
public import Foundation
internal import OrderedCollections
internal import Processes
internal import Search
internal import System
internal import Tagged
public import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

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
        case point(at: CGPoint, window: CGWindowID? = nil)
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

extension InterfaceQuery {
    private struct ScanState: Sendable {
        var pending: [(element: AXUIElement, depth: Int)]
        var cursor: Int
        var expanded: [AXUIElement: Int]
        var matches: [(target: ScopedQueryElement, attributes: [Results.Attribute])]
        var hits: Int
        var visited: Int
        var limits: OrderedSet<Results.Limit>
    }

    private struct NodeOutcome: Sendable {
        let node: (handle: AXElementHandle, depth: Int)
        let target: ScopedQueryElement?
        let remaining: Int
        let outcome: Result<(successors: (answer: AXError, elements: [AXElementHandle], truncated: Bool)?, projected: (attributes: [Results.Attribute]?, unavailable: Bool)?), WindowServerError>?
    }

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
        let initialPending: [(element: AXUIElement, depth: Int)] = native ? (search?.elements ?? []).map { element in (element, 1) } : [(root.element, 0)]
        let initialLimits: OrderedSet<Results.Limit> =
            switch search?.answer {
            case .success where initialPending.count == budget: [.nodes]
            case .success, .parameterizedAttributeUnsupported, .notImplemented, .noValue, nil: []
            case .some: [.unavailable]
            }
        let settled = try await scan(
            ScanState(pending: initialPending, cursor: 0, expanded: [:], matches: [], hits: 0, visited: 0, limits: initialLimits), under: root, in: scope, via: workers, budget: budget,
            maximum: maximum, native: native, asked: asked, filters: filters)
        return (settled.matches, settled.visited, Array(settled.limits))
    }

    private func scan(
        _ current: ScanState, under root: ScopedQueryElement, in scope: ProcessInstance, via workers: ProcessAXWorkerPool, budget: Int, maximum: Int, native: Bool, asked: [NSAccessibility.Attribute],
        filters: [NSAccessibility.Attribute]
    ) async throws(WindowServerError) -> ScanState {
        let available = order == .depthFirst ? current.pending.count : current.pending.count - current.cursor
        let remainingBudget = budget - current.visited
        switch (available, remainingBudget, current.hits - offset >= limit, Task.isCancelled) {
        case (0, _, _, _), (_, _, _, true): return current
        case (_, _, true, false):
            var done = current
            done.limits.append(.results)
            return done
        case (_, ...0, false, false):
            var done = current
            done.limits.append(.nodes)
            return done
        case (_, _, false, false):
            var next = current
            let capacity = min(available, remainingBudget)
            let matches = min(capacity, limit - max(0, current.hits - offset))
            let skipped = min(capacity - matches, max(0, offset - current.hits))
            let needed = matches + skipped
            let waveSize: Int =
                switch order {
                case .depthFirst: 1
                case .breadthFirst, .native: min(capacity, max(8, needed + min(needed, capacity - needed)))
                }
            let batch: [(element: AXUIElement, depth: Int)] =
                switch order {
                case .depthFirst: next.pending.popLast().map { node in [node] } ?? []
                case .breadthFirst, .native: Array(next.pending[next.cursor..<(next.cursor + waveSize)])
                }
            next.cursor += order == .depthFirst ? 0 : waveSize
            let queuedAfterBatch = order == .depthFirst ? next.pending.count : next.pending.count - next.cursor
            let planned = batch.enumerated().map {
                offsetInWave, node -> (node: (handle: AXElementHandle, depth: Int), target: ScopedQueryElement?, remaining: Int, childLimit: Int?, projecting: Bool) in
                let target = node.depth == 0 ? root : ScopedQueryElement(node.element, in: scope)
                let remaining = maximum - node.depth
                let prior = next.expanded[node.element]
                let capacity = max(0, remainingBudget - offsetInWave - 1)
                let childLimit: Int? =
                    switch (relation, remaining) {
                    case (.root, _): nil
                    case _ where native || remaining <= (prior ?? -1): nil
                    case (_, 1...): order == .depthFirst ? capacity : max(0, capacity - queuedAfterBatch)
                    case (.children, _) where node.depth > 0: nil
                    default: 0
                    }
                let projecting = prior == nil && (relation == .root || node.depth > 0)
                return ((AXElementHandle(node.element), node.depth), target, remaining, childLimit, projecting)
            }
            let outcomes: [NodeOutcome] = await planned.concurrentMap { item in
                let outcome:
                    Result<(successors: (answer: AXError, elements: [AXElementHandle], truncated: Bool)?, projected: (attributes: [Results.Attribute]?, unavailable: Bool)?), WindowServerError>? =
                        switch item.target {
                        case let target?:
                            await Result { () async throws(WindowServerError) in
                                try await target.read(in: scope, via: workers) { element in
                                    let page = item.childLimit.map { count in element.elementPage(.children, limit: count) }
                                    let successors = page.map { page in (answer: page.answer, elements: page.elements.map(AXElementHandle.init), truncated: page.truncated) }
                                    let projected = item.projecting ? projection(of: element, asking: asked, filtering: filters) : nil
                                    return (successors, projected)
                                }
                            }
                        case nil: nil
                        }
                return NodeOutcome(node: item.node, target: item.target, remaining: item.remaining, outcome: outcome)
            }
            let folded = outcomes.reduce(into: (state: next, halted: false, failure: WindowServerError?.none)) { acc, entry in
                switch (acc.halted, entry.target, entry.outcome) {
                case (true, _, _): ()
                case (false, nil, _): acc.state.limits.append(.unavailable)
                case (false, _?, .failure(let rejected)?) where entry.node.depth == 0:
                    acc.failure = rejected
                    acc.halted = true
                case (false, _?, .failure?), (false, _?, nil): acc.state.limits.append(.unavailable)
                case (false, _?, .success) where acc.state.hits - offset >= limit:
                    acc.state.limits.append(.results)
                    acc.halted = true
                case (false, let target?, .success((let successors, let projected))?):
                    acc.state.visited += 1
                    acc.state.expanded[entry.node.handle.element] = max(entry.remaining, acc.state.expanded[entry.node.handle.element] ?? -1)
                    let capacity = max(0, budget - acc.state.visited)
                    switch successors {
                    case let page?:
                        let children = page.elements.map(\.element).filter { child in acc.state.expanded[child].map { prior in prior < entry.remaining - 1 } ?? true }.map { child in
                            (child, entry.node.depth + 1)
                        }
                        acc.state.pending.append(contentsOf: order == .depthFirst ? Array(children.reversed()) : children)
                        let excess = order == .depthFirst ? max(0, acc.state.pending.count - capacity) : 0
                        acc.state.pending.removeFirst(excess)
                        let cut: Results.Limit? = page.truncated || excess > 0 ? entry.remaining == 0 ? .depth : .nodes : nil
                        let unavailable: Results.Limit? = page.answer == .success || page.answer.isAbsent ? nil : .unavailable
                        acc.state.limits.formUnion([cut, unavailable].compactMap(\.self))
                    case nil: ()
                    }
                    acc.state.limits.formUnion(projected?.unavailable == true ? [.unavailable] : [])
                    switch projected?.attributes {
                    case let values?:
                        let accepted = acc.state.hits >= offset
                        acc.state.hits += 1
                        acc.state.matches.append(contentsOf: accepted ? [(target, values)] : [])
                    case nil: ()
                    }
                }
            }
            return switch (folded.failure, folded.halted) {
            case (let error?, _): throw error
            case (nil, true): folded.state
            case (nil, false): try await scan(folded.state, under: root, in: scope, via: workers, budget: budget, maximum: maximum, native: native, asked: asked, filters: filters)
            }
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
        let requested = (withheld == nil ? asked : asked.filter(metadata.contains)).filter { attribute in subrole == nil || attribute != .subrole }
        let batch = element.attributeBatch(requested)
        let observedSubrole: AXAttributeBatch.Observation? =
            switch (asked.contains(.subrole), subrole?.answer, subrole?.value) {
            case (true, .success, let value?): .value(value)
            case (true, .success, nil): .malformed
            case (true, .cannotComplete, _): .unanswered
            case (true, let refused?, _): .refused(refused)
            case (false, _, _), (true, nil, _): nil
            }
        let evidence = Dictionary(batch.slots.map { slot in (slot.attribute, slot.observation) }) { first, _ in first }.merging(observedSubrole.map { observation in [.subrole: observation] } ?? [:]) {
            first, _ in first
        }
        let incomplete =
            withheld != nil && filters.contains { key in !metadata.contains(key) }
            || evidence.contains { attribute, observation in
                switch (filters.contains(attribute), observation) {
                case (true, .unanswered), (true, .malformed): true
                case (true, .refused(let answer)): answer != .noValue && answer != .attributeUnsupported
                case (_, _): false
                }
            }
        let values = batch.values.merging(subrole.flatMap { read in read.answer == .success ? read.value.map { value in [.subrole: value] } : nil } ?? [:]) { first, _ in first }
        let matched =
            (criteria.role.map { role in values[.role]?.text == role.rawValue } ?? true) && (criteria.identifier.map { identifier in values[.identifier]?.text == identifier } ?? true)
            && (criteria.label.map { label in [values[.title]?.text, values[.description]?.text].contains(label) } ?? true) && (criteria.value.map { value in values[.value]?.scalar == value } ?? true)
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

    private static func owns(_ owner: ProcessInstance, in scope: ProcessInstance) -> Bool {
        switch owner.pid == scope.pid {
        case true: owner == scope && isLiving(scope)
        case false:
            switch Result(catching: { () throws(Errno) in try ProcessResponsibility.responsible(for: owner.pid) }) {
            case .success(scope.pid): isLiving(owner) && isLiving(scope)
            default: false
            }
        }
    }

    private static func isLiving(_ process: ProcessInstance) -> Bool { Result { () throws(Errno) in try process.presence() }[case: \.success] == .living }

    func read<Value: Sendable>(
        in scope: ProcessInstance, via workers: ProcessAXWorkerPool, _ operation: @escaping @Sendable (AXUIElement) throws(WindowServerError) -> Value
    ) async throws(WindowServerError) -> Value {
        let worker = try workers.worker(for: receiver.pid)
        return try await worker.perform { () throws(WindowServerError) -> Value in
            try validate(in: scope)
            let value = try operation(worker.timed(element))
            try validate(in: scope)
            return value
        }
    }

    private func validate(in scope: ProcessInstance) throws(WindowServerError) {
        switch element.actualProcess ?? owner.pid {
        case receiver.pid where Self.owns(owner, in: scope) && (receiver == owner || Self.isLiving(receiver)): return
        default: throw .init(.noSuchProcess)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {

    // --- [ACTIONS]

    public func actions(for reference: ElementReference) async throws(AutomationError) -> [InterfaceAction] {
        try requireOpen()
        let target = try scopedElement(reference)
        let read = try await AutomationError.catching(as: AutomationError.Reason.init) { () async throws(WindowServerError) in
            try await target.read(in: instance.process, via: axWorkers) { element throws(WindowServerError) -> [InterfaceAction] in
                let offered = element.actions()
                let actions = try offered.answer.answered(offered.actions, process: element.process) ?? []
                let descriptions = element.actionDescriptions(for: actions)
                return actions.map { action in InterfaceAction(identifier: action.rawValue, label: descriptions[action]) }
            }
        }
        try requireOpen()
        return read
    }

    func invoke(_ action: NSAccessibility.Action, on reference: ElementReference) async throws(AutomationError) -> ActionStep.StepOutcome {
        try requireOpen()
        let target = try scopedElement(reference)
        switch open.values.contains(where: { $0.modal && !$0.closed }) {
        case false: ()
        case true:
            let location = try await AutomationError.catching(as: AutomationError.Reason.init) { () async throws(WindowServerError) -> (window: CGWindowID?, point: CGPoint?) in
                try await target.read(in: instance.process, via: axWorkers) { element throws(WindowServerError) -> (window: CGWindowID?, point: CGPoint?) in
                    let placed = element.attributeBatch([.window, .activationPoint, .position, .size])
                    let values = try placed.answer.answered(placed.values, process: element.process) ?? [:]
                    let window = element.drawingWindowID ?? values[.window]?.element.flatMap { id in placed.handles[id.rawValue].drawingWindowID }
                    let point = values[.activationPoint]?.point ?? values.frame.map { frame in CGPoint(x: frame.midX, y: frame.midY) }
                    return (window, point)
                }
            }
            try requireReachable(control: reference.binding, window: location.window, point: location.point)
        }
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

    // --- [QUERIES]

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

    private func queryRoot(_ root: InterfaceQuery.Root) async throws(AutomationError) -> ScopedQueryElement {
        let absent = AutomationError(.absent)
        let scope = instance.process
        let reached: AXUIElement?
        switch root {
        case .element(let ref): return try scopedElement(ref)
        case .window(let number): return try await queryWindow(number, missing: absent)
        case .application: reached = applicationElement
        case .point(let point, let number): return try await queryPoint(point, in: number)
        case .focused:
            let app =
                switch ScopedQueryElement(applicationElement, in: scope) {
                case let app?: app
                case nil: throw absent
                }
            reached = try await AutomationError.catching(as: AutomationError.Reason.init) { () async throws(WindowServerError) in
                try await app.read(in: scope, via: axWorkers) { target throws(WindowServerError) -> AXUIElement? in
                    let read = target.rawAttribute(.focusedUIElement)
                    return try read.answer.answered(read.value, process: target.process).flatMap(AXUIElement.decode)
                }
            }
        }
        return switch reached.flatMap({ element in ScopedQueryElement(element, in: scope) }) {
        case let target?: target
        case nil: throw absent
        }
    }

    private func queryPoint(_ point: CGPoint, in number: CGWindowID?) async throws(AutomationError) -> ScopedQueryElement {
        let absent = AutomationError(.absent)
        let scope = instance.process
        let records = number == nil ? [] : connection.windows(reading: [.title])
        let window: WindowRecord? =
            switch (Float(point.x).isFinite && Float(point.y).isFinite, number) {
            case (false, _): throw .init(.outsideDisplays)
            case (true, let number?):
                switch records.first(where: { $0.id == number }) {
                case let record? where record.bounds.contains(point): record
                case .some: throw AutomationError(.outsideWindow)
                case nil: throw absent
                }
            case (true, nil): nil
            }
        let application: ScopedQueryElement =
            switch ScopedQueryElement(window.map { AXUIElementCreateApplication($0.ownerPID) } ?? applicationElement, in: scope) {
            case let application?: application
            case nil: throw absent
            }
        let reached = try await AutomationError.catching(as: AutomationError.Reason.init) { () async throws(WindowServerError) -> AXUIElement? in
            try await application.read(in: scope, via: axWorkers) { target throws(WindowServerError) -> AXUIElement? in
                let result = (window == nil ? AXUIElementCreateSystemWide() : target).element(at: point)
                return try result.answer.answered(result.element, process: target.process)
            }
        }
        let hit: ScopedQueryElement =
            switch reached.flatMap({ element in ScopedQueryElement(element, in: scope) }) {
            case let hit?: hit
            case nil: throw absent
            }
        switch window {
        case nil: return hit
        case let window?:
            let matches = try await AutomationError.catching(as: AutomationError.Reason.init) { () async throws(WindowServerError) -> Bool in
                try await hit.read(in: scope, via: axWorkers) { element throws(WindowServerError) -> Bool in
                    let identifies = { (element: AXUIElement) in element.drawingWindowID == window.id || element.drawingWindow(using: records) == window.id }
                    switch element.drawingWindowID {
                    case .some: return identifies(element)
                    case nil:
                        let enclosing = element.rawAttribute(.window)
                        return try enclosing.answer.answered(enclosing.value, process: element.process).flatMap(AXUIElement.decode).map(identifies) ?? false
                    }
                }
            }
            return switch connection.window(id: window.id, reading: []) {
            case let current? where matches && current.ownerPID == window.ownerPID && current.bounds == window.bounds: hit
            case .some, nil: throw absent
            }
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
                case let answer where answer == .success || answer.isAbsent: page
                case let refused: throw .init(refused, process: row.ownerPID)
                }
            }
        }
        let workers = axWorkers
        let windows = page.answer == .success ? page.elements : []
        let candidatesInScope = windows.prefix(while: { _ in !Task.isCancelled }).compactMap { ScopedQueryElement($0, in: scope) }
        let fallback = !page.truncated && uniqueSignature
        let probe: @Sendable (ScopedQueryElement) async throws(AutomationError) -> (target: ScopedQueryElement, direct: Bool)? = { candidate async throws(AutomationError) in
            let result: Result<(target: ScopedQueryElement, direct: Bool)?, WindowServerError> = await Result { () async throws(WindowServerError) in
                try await candidate.read(in: scope, via: workers) { element -> (target: ScopedQueryElement, direct: Bool)? in
                    switch element.drawingWindowID {
                    case let direct? where direct == number: return (candidate, true)
                    case nil where fallback:
                        let values = element.attributeBatch([.position, .size, .title]).values
                        return values.frame == row.bounds && values[.title]?.text == row.title ? (candidate, false) : nil
                    case .some, nil: return nil
                    }
                }
            }
            return switch result {
            case .success(let matched): matched
            case .failure(let failure) where failure.reason == .notOpen || failure.reason == .noSuchProcess || failure.reason.isAbsent: nil
            case .failure(let failure): throw AutomationError(failure)
            }
        }
        let matches: [(target: ScopedQueryElement, direct: Bool)] = try await candidatesInScope.concurrentMap(probe).compactMap(\.self)
        try requireOpen()
        let direct = matches.filter(\.direct)
        let candidates = direct.isEmpty ? matches : direct
        return switch (candidates.count, connection.window(id: number)?.ownerPID) {
        case (1, let owner?) where owner == row.ownerPID && Result(catching: { () throws(Errno) in try app.owner.presence() })[case: \.success] == .living: candidates[0].target
        case (2..., _): throw .init(.unmatched(SearchError(subject: "accessibility window", reason: .ambiguous)))
        case (_, _): throw missing
        }
    }

    func worker(for element: AXUIElement) throws(AutomationError) -> ProcessAXWorker {
        let pid = element.process.flatMap { pid in pid > 0 ? pid : nil } ?? instance.process.pid
        return try AutomationError.catching(as: AutomationError.Reason.init) { () throws(WindowServerError) in try axWorkers.worker(for: pid) }
    }

    // --- [REFERENCES]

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
