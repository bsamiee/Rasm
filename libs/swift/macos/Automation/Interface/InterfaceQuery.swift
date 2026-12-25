internal import Algorithms
public import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
public import CasePaths
internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
internal import Encoding
public import Foundation
internal import IdentifiedCollections
internal import MemberwiseInit
internal import OrderedCollections
internal import Processes
internal import Search
internal import System
public import WindowServer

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

    public enum Order: String, CaseIterable, Decodable, Sendable {
        case breadthFirst
        case depthFirst
    }

    public enum Candidates: Decodable, Sendable {
        private enum CodingKeys: String, CodingKey {
            case tag = "_tag"
            case depth
            case order
            case keys
            case visibleOnly
        }

        private enum Tag: String, Decodable {
            case root
            case children
            case descendants
            case search
        }

        case root
        case children
        case descendants(depth: Int? = nil, order: Order = .breadthFirst)
        case search(keys: [NSAccessibilitySearchKey] = [], visibleOnly: Bool = false)

        public init(from decoder: any Decoder) throws(any Error) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            self =
                switch try fields.decode(Tag.self, forKey: .tag) {
                case .root: .root
                case .children: .children
                case .descendants: try .descendants(depth: fields.decodeIfPresent(Int.self, forKey: .depth), order: fields.decodeIfPresent(Order.self, forKey: .order) ?? .breadthFirst)
                case .search:
                    try .search(
                        keys: (fields.decodeIfPresent([String].self, forKey: .keys) ?? []).map(NSAccessibilitySearchKey.init(rawValue:)),
                        visibleOnly: fields.decodeIfPresent(Bool.self, forKey: .visibleOnly) ?? false)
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
                role: fields.decodeIfPresent(String.self, forKey: .role).map(NSAccessibility.Role.init(rawValue:)), identifier: fields.decode(forKey: .identifier),
                label: fields.decode(forKey: .label), value: fields.decode(forKey: .value))
        }

        var searchKeys: [NSAccessibilitySearchKey] {
            switch role {
            case .button?, .popUpButton?: [.buttonSearchKey, .controlSearchKey]
            case .checkBox?: [.checkBoxSearchKey, .controlSearchKey]
            case .colorWell?, .incrementor?, .slider?: [.controlSearchKey]
            case .headingRole?: [.headingSearchKey]
            case .link?: [.linkSearchKey]
            case .outline?: [.outlineSearchKey, .controlSearchKey]
            case .radioGroup?: [.radioGroupSearchKey]
            case .table?: [.tableSearchKey]
            case .textArea?, .textField?: [.textFieldSearchKey]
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
            case malformed
            case protected

            func compactMap<Other: Hashable & Sendable>(_ transform: (Element) -> Other?) -> Observation<Other> {
                switch self {
                case .value(let value): value.compactMap(transform).map(Observation<Other>.value(value:)) ?? .malformed
                case .refused(let code): .refused(code: code)
                case .unanswered: .unanswered
                case .malformed: .malformed
                case .protected: .protected
                }
            }
        }

        public enum Limit: String, Encodable, Hashable, Sendable {
            case nodes
            case depth
            case results
            case unavailable
        }

        public struct Attribute: Encodable, Sendable {
            public let name: String
            public let observation: Observation<ElementReference>
        }

        public struct Match: Encodable, Sendable {
            public let reference: ElementReference
            public let attributes: [Attribute]
        }

        public let matches: [Match]
        public let visited: Int
        public let limits: [Limit]
    }

    private enum CodingKeys: CodingKey {
        case root
        case candidates
        case matching
        case attributes
        case offset
        case limit
    }

    public static let defaultAttributes: [NSAccessibility.Attribute] = [.role, .identifier, .title]
    public static let defaultLimit = 32

    public var root: Root
    public var candidates: Candidates
    public var criteria: Criteria
    public var attributes: [NSAccessibility.Attribute]
    public var offset: Int
    public var limit: Int

    public init(
        root: Root = .application, candidates: Candidates? = nil, matching criteria: Criteria = Criteria(), attributes: [NSAccessibility.Attribute] = defaultAttributes, offset: Int = 0,
        limit: Int = defaultLimit
    ) {
        let implied: Candidates =
            switch root {
            case .application, .window: .descendants()
            case .focused, .point, .element: .root
            }
        (self.root, self.candidates, self.criteria, self.attributes, self.offset, self.limit) = (root, candidates ?? implied, criteria, attributes, offset, limit)
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self = try Self(
            root: fields.decodeIfPresent(Root.self, forKey: .root) ?? .application, candidates: fields.decode(forKey: .candidates),
            matching: fields.decodeIfPresent(Criteria.self, forKey: .matching) ?? Criteria(),
            attributes: fields.decodeIfPresent([String].self, forKey: .attributes)?.map(NSAccessibility.Attribute.init(rawValue:)) ?? Self.defaultAttributes,
            offset: fields.decodeIfPresent(Int.self, forKey: .offset) ?? 0, limit: fields.decodeIfPresent(Int.self, forKey: .limit) ?? Self.defaultLimit)
    }

    fileprivate func requireBounds(attributes maximum: Int) throws(AutomationError) {
        let depth =
            switch candidates {
            case .descendants(let depth, _): depth ?? 0
            case .root, .children, .search: 0
            }
        switch (depth, offset, limit, attributes.count) {
        case (0..., 0..., 1..., ...maximum): ()
        default: throw .invalidStep(field: .range, rules: [.invalidQueryBounds(maxProjectedAttributes: maximum)])
        }
    }
}

extension InterfaceQuery { fileprivate static let metadata: Set<NSAccessibility.Attribute> = [.role, .subrole, .identifier, .title, .description, .help, .enabled, .position, .size] }

extension InterfaceQuery.Results.Observation<AXElementHandle> {
    fileprivate init(_ observed: AXUIElement.Observation) {
        self =
            switch observed {
            case .value(let value): .value(value: value)
            case .refused(let answer): .refused(code: answer.rawValue)
            case .unanswered: .unanswered
            case .malformed: .malformed
            }
    }

    fileprivate var value: AttributeValue<AXElementHandle>? {
        switch self {
        case .value(let value): value
        case .refused, .unanswered, .malformed, .protected: nil
        }
    }

    fileprivate var isAnswered: Bool {
        switch self {
        case .value: true
        case .refused(let code): AXError(rawValue: code)?.isAbsent == true
        case .unanswered, .malformed, .protected: false
        }
    }

    fileprivate func guarded(_ attribute: NSAccessibility.Attribute, by subrole: Self) -> Self {
        switch subrole {
        case _ where InterfaceQuery.metadata.contains(attribute): self
        case .value(let value) where value.text == NSAccessibility.Subrole.secureTextField.rawValue: .protected
        case .value(let value) where value.text == nil: .malformed
        case .value, .refused, .unanswered, .malformed, .protected: subrole.isAnswered ? self : subrole
        }
    }
}

extension InterfaceQuery {
    fileprivate func matches(
        under root: ScopedQueryElement, in scope: ProcessInstance, via service: AccessibilityService, budget: Int
    ) async throws(WindowServerError) -> Traversal<AXElementHandle, (target: ScopedQueryElement, attributes: [(name: String, observation: Results.Observation<AXElementHandle>)])> {
        let top = [AXElementHandle(root.element)]
        let plan: (starts: [AXElementHandle], levels: Int?, countsBelow: Bool, order: Order, cuts: OrderedSet<Results.Limit>)
        switch candidates {
        case .root: plan = (top, nil, false, .breadthFirst, [])
        case .children: plan = (top, 1, false, .breadthFirst, [])
        case .descendants(let depth, let order): plan = (top, depth ?? .max, true, order, [])
        case .search(let keys, let visibleOnly):
            let found = try await root.read(in: scope, via: service) { element in
                Result { () throws(WindowServerError) in
                    try element.nativeSearch(keys.isEmpty ? criteria.searchKeys : keys, limit: budget, containing: criteria.label, visibleOnly: visibleOnly)?.map(AXElementHandle.init)
                }
            }
            plan =
                switch found {
                case .success(let elements?): (elements, nil, false, .breadthFirst, elements.count == budget ? [.nodes] : [])
                case _ where !keys.isEmpty || visibleOnly: ([], nil, false, .breadthFirst, [.unavailable])
                case .success(nil): (top, .max, true, .breadthFirst, [])
                case .failure: (top, .max, true, .breadthFirst, [.unavailable])
                }
        }
        return try await Traversal(from: plan.starts, levels: plan.levels, countingBelow: plan.countsBelow, order: plan.order, offset: offset, limit: limit, budget: budget, cuts: plan.cuts).completed
        { visits throws(WindowServerError) in
            let wave = Dictionary(visits.map { visit in (visit.node.element, (childLimit: visit.childLimit, isCandidate: visit.isCandidate)) }) { first, _ in first }
            let targets = ScopedQueryElement.scoped(Array(wave.keys), in: scope)
            let elements = Array(targets.keys)
            let outcomes = await service.access(elements) { element in
                let visit = wave[element, default: (childLimit: nil, isCandidate: false)]
                return read(element, children: visit.childLimit, projecting: visit.isCandidate)
            }
            let answers = Dictionary(zip(elements, outcomes)) { first, _ in first }
            let current = Set(targets.values.uniqued(on: \.receiver).filter { target in target.isCurrent(in: scope) }.map(\.receiver))
            return try visits.map { visit throws(WindowServerError) in
                let element = visit.node.element
                switch (answers[element], targets[element]) {
                case (.success(let answer)?, let target?) where current.contains(target.receiver):
                    return .init(children: answer.children, isTruncated: answer.isTruncated, match: answer.attributes.map { attributes in (target, attributes) }, isComplete: answer.isComplete)
                case (.failure(let failure)?, _) where element == root.element: throw failure
                case (_, _) where element == root.element: throw .noSuchProcess
                case (_, _): return nil
                }
            }
        }
    }

    private func read(
        _ element: AXUIElement, children childLimit: Int?, projecting isCandidate: Bool
    ) -> (children: [AXElementHandle], isTruncated: Bool, attributes: [(name: String, observation: Results.Observation<AXElementHandle>)]?, isComplete: Bool) {
        let (children, isTruncated, isListed): ([AXUIElement], Bool, Bool) =
            switch childLimit.map({ limit in Result { () throws(WindowServerError) in try element.elements(.children, limit: limit) } }) {
            case .success(let page)?: (page.elements, page.truncated, true)
            case .failure?: ([], false, false)
            case nil: ([], false, true)
            }
        let projected = isCandidate ? project(element) : (attributes: nil, isComplete: true)
        return (children.map(AXElementHandle.init), isTruncated, projected.attributes, projected.isComplete && isListed)
    }

    private func project(_ element: AXUIElement) -> (attributes: [(name: String, observation: Results.Observation<AXElementHandle>)]?, isComplete: Bool) {
        let tests = criteria.tests
        let tested = tests.flatMap(\.attributes)
        let read = { (names: [NSAccessibility.Attribute]) in
            let read = element.attributes([.subrole] + names)
            let subrole = read.observations[.subrole].map(Results.Observation<AXElementHandle>.init) ?? .malformed
            let guarded = read.observations.map { name, observation in (name, Results.Observation<AXElementHandle>(observation).guarded(name, by: subrole)) }
            return (answer: read.answer, observed: Dictionary(uniqueKeysWithValues: guarded))
        }
        let first = read(tests.isEmpty ? attributes : tested)
        let isMatch = tests.allSatisfy { test in test.attributes.compactMap { name in first.observed[name]?.value }.contains(where: test.accepts) }
        let shown = isMatch && !tests.isEmpty ? read(attributes) : first
        let projected: [(name: String, observation: Results.Observation<AXElementHandle>)] = isMatch ? attributes.map { name in (name.rawValue, shown.observed[name] ?? .malformed) } : []
        let isAnswered: Bool = tested.allSatisfy { name in first.observed[name]?.isAnswered == true }
        return (isMatch ? projected : nil, first.answer == .success && shown.answer == .success && isAnswered)
    }
}

struct ScopedQueryElement: Sendable {
    let element: AXUIElement
    let owner: ProcessInstance
    let receiver: ProcessInstance
}

extension ScopedQueryElement {
    init?(_ element: AXUIElement, in scope: ProcessInstance) {
        switch element.process.flatMap({ pid in Result { () throws(Errno) in try ProcessInstance(of: pid) }[case: \.success] }) {
        case let owner? where Self.owns(owner, in: scope):
            let pid = element.actualProcess ?? owner.pid
            switch pid == owner.pid ? owner : Result(catching: { () throws(Errno) in try ProcessInstance(of: pid) })[case: \.success] {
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

    func isCurrent(in scope: ProcessInstance) -> Bool { (element.actualProcess ?? owner.pid) == receiver.pid && Self.owns(owner, in: scope) && (receiver == owner || Self.isLiving(receiver)) }

    func read<Value: Sendable>(
        in scope: ProcessInstance, via service: AccessibilityService, _ operation: @escaping @Sendable (AXUIElement) throws(WindowServerError) -> Value
    ) async throws(WindowServerError) -> Value {
        let worker = try service.worker(for: receiver.pid)
        return try await worker.perform { () throws(WindowServerError) -> Value in
            try requireCurrent(in: scope)
            let value = try operation(worker.timed(element))
            try requireCurrent(in: scope)
            return value
        }
    }

    private func requireCurrent(in scope: ProcessInstance) throws(WindowServerError) {
        switch isCurrent(in: scope) {
        case true: ()
        case false: throw .noSuchProcess
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {

    // --- [ACTIONS]

    public func actions(for reference: ElementReference) async throws(AutomationError) -> [InterfaceAction] {
        try requireOpen()
        let target = try scopedElement(reference)
        let read = try await AutomationError.catching {
            try await target.read(in: instance.process, via: accessibility) { element throws(WindowServerError) -> [InterfaceAction] in
                let actions = try element.actions()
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
            let location = try await AutomationError.catching { () async throws(any Error) -> (window: CGWindowID?, point: CGPoint?) in
                try await target.read(in: instance.process, via: accessibility) { element throws(WindowServerError) -> (window: CGWindowID?, point: CGPoint?) in
                    let placed = try element.attributes([.window, .activationPoint, .position, .size]).answered()
                    let point = placed.values[.activationPoint]?.point ?? placed.values.frame.map { frame in CGPoint(x: frame.midX, y: frame.midY) }
                    return (element.drawingWindowID ?? placed.elements(.window).first?.drawingWindowID, point)
                }
            }
            try requireReachable(control: reference, window: location.window, point: location.point)
        }
        let result = try await AutomationError.catching {
            try await target.read(in: instance.process, via: accessibility) { element -> (status: AXError, available: [String], disabled: Bool) in
                let allowed = element.attributes([.enabled]).values[.enabled]?.bool != false
                let status = allowed ? element.performAction(action) : .actionUnsupported
                let offered = status == .actionUnsupported && allowed ? (try? element.actions()) ?? [] : []
                return (status, offered.map(\.rawValue), !allowed)
            }
        }
        return switch (result.status, result.disabled) {
        case (.success, _): ActionStep.StepOutcome(proof: .accepted)
        case (_, true): throw .disabled
        case (.actionUnsupported, false): throw .unmatched(SearchError(subject: "action", query: action.rawValue, candidates: result.available))
        case (let refused, false): throw .init(refused, process: instance.process, call: .action)
        }
    }

    // --- [QUERIES]

    public func query(_ request: InterfaceQuery) async throws(AutomationError) -> InterfaceQuery.Results {
        try requireOpen()
        try request.requireBounds(attributes: policy.maxProjectedAttributes)
        let root = try await queryRoot(request.root)
        let found = try await AutomationError.catching { try await request.matches(under: root, in: instance.process, via: accessibility, budget: min(policy.walkBudget, policy.handleLimit)) }
        try requireOpen()
        let matches = found.matches.map { match in
            InterfaceQuery.Results.Match(
                reference: bind(match.target),
                attributes: match.attributes.map { name, observation in InterfaceQuery.Results.Attribute(name: name, observation: observation.compactMap { handle in bind(handle.element) }) })
        }
        pruneHandles()
        return InterfaceQuery.Results(matches: matches, visited: found.visited, limits: found.limits)
    }

    private func queryRoot(_ root: InterfaceQuery.Root) async throws(AutomationError) -> ScopedQueryElement {
        let absent = AutomationError.absent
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
            reached = try await AutomationError.catching {
                try await app.read(in: scope, via: accessibility) { target throws(WindowServerError) -> AXUIElement? in try target.WindowServer::elements(.focusedUIElement).first }
            }
        }
        return switch reached.flatMap({ element in ScopedQueryElement(element, in: scope) }) {
        case let target?: target
        case nil: throw absent
        }
    }

    private func queryPoint(_ point: CGPoint, in number: CGWindowID?) async throws(AutomationError) -> ScopedQueryElement {
        let absent = AutomationError.absent
        let scope = instance.process
        let records = try AutomationError.catching { try connection.windows(number == nil ? [] : nil, reading: [.title]) }
        let window: WindowRecord? =
            switch (Float(point.x).isFinite && Float(point.y).isFinite, number) {
            case (false, _): throw .outsideDisplays
            case (true, let number?):
                switch records[id: number] {
                case let record? where record.bounds.contains(point): record
                case .some: throw AutomationError.outsideWindow
                case nil: throw absent
                }
            case (true, nil): nil
            }
        let application: ScopedQueryElement =
            switch ScopedQueryElement(window.map { AXUIElementCreateApplication($0.ownerPID) } ?? applicationElement, in: scope) {
            case let application?: application
            case nil: throw absent
            }
        let reached = try await AutomationError.catching { () async throws(any Error) -> AXUIElement? in
            try await application.read(in: scope, via: accessibility) { target throws(WindowServerError) -> AXUIElement? in
                try (window == nil ? AXUIElementCreateSystemWide() : target).element(at: point)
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
            let matches = try await AutomationError.catching { () async throws(any Error) -> Bool in
                try await hit.read(in: scope, via: accessibility) { element throws(WindowServerError) -> Bool in
                    let identifies = { (element: AXUIElement) in element.drawingWindowID == window.id || element.drawingWindow(using: records) == window.id }
                    return switch element.drawingWindowID {
                    case .some: identifies(element)
                    case nil: try element.WindowServer::elements(.window).first.map(identifies) ?? false
                    }
                }
            }
            return switch try AutomationError.catching({ try connection.window(id: window.id, reading: []) }) {
            case let current? where matches && current.ownerPID == window.ownerPID && current.bounds == window.bounds: hit
            case .some, nil: throw absent
            }
        }
    }

    private func queryWindow(_ number: CGWindowID, missing: AutomationError) async throws(AutomationError) -> ScopedQueryElement {
        let records = try AutomationError.catching { try connection.windows(reading: [.title]) }
        let scope = instance.process
        let selection: (row: WindowRecord, app: ScopedQueryElement) =
            switch records[id: number].flatMap({ row in ScopedQueryElement(AXUIElementCreateApplication(row.ownerPID), in: scope).map { (row, $0) } }) {
            case let selected?: selected
            case nil: throw missing
            }
        let (row, app) = selection
        let budget = policy.walkBudget
        let uniqueSignature = row.title != nil && records.count(where: { record in record.bounds == row.bounds && record.title == row.title && record.ownerPID == row.ownerPID }) == 1
        let page = try await AutomationError.catching { try await app.read(in: scope, via: accessibility) { target throws(WindowServerError) in try target.elements(.windows, limit: budget) } }
        let service = accessibility
        let candidatesInScope = page.elements.prefix(while: { _ in !Task.isCancelled }).compactMap { ScopedQueryElement($0, in: scope) }
        let fallback = !page.truncated && uniqueSignature
        let probe: @Sendable (ScopedQueryElement) async throws(AutomationError) -> (target: ScopedQueryElement, direct: Bool)? = { candidate async throws(AutomationError) in
            let result: Result<(target: ScopedQueryElement, direct: Bool)?, WindowServerError> = await Result { () async throws(WindowServerError) in
                try await candidate.read(in: scope, via: service) { element -> (target: ScopedQueryElement, direct: Bool)? in
                    switch element.drawingWindowID {
                    case let direct? where direct == number: return (candidate, true)
                    case nil where fallback:
                        let values = element.attributes([.position, .size, .title]).values
                        return values.frame == row.bounds && values[.title]?.text == row.title ? (candidate, false) : nil
                    case .some, nil: return nil
                    }
                }
            }
            return switch result {
            case .success(let matched): matched
            case .failure(let failure) where failure == .notOpen || failure == .noSuchProcess || failure.isAbsent: nil
            case .failure(let failure): throw AutomationError(failure)
            }
        }
        let matches: [(target: ScopedQueryElement, direct: Bool)] = try await candidatesInScope.concurrentMap(probe).compactMap(\.self)
        try requireOpen()
        let direct = matches.filter(\.direct)
        let candidates = direct.isEmpty ? matches : direct
        return switch (candidates.count, (try? connection.window(id: number, reading: []))?.ownerPID) {
        case (1, let owner?) where owner == row.ownerPID && Result(catching: { () throws(Errno) in try app.owner.presence() })[case: \.success] == .living: candidates[0].target
        case (2..., _): throw .unmatched(SearchError(subject: "accessibility window", reason: .ambiguous))
        case (_, _): throw missing
        }
    }

    func worker(for element: AXUIElement) throws(AutomationError) -> ProcessAXWorker { try AutomationError.catching { try accessibility.worker(for: element.process ?? instance.process.pid) } }

    // --- [REFERENCES]

    func bind(_ element: AXUIElement) -> ElementReference? { (policy.handleLimit > 0 ? ScopedQueryElement(element, in: instance.process) : nil).map(bind) }

    private func bind(_ target: ScopedQueryElement) -> ElementReference { .bound(ElementReference.Slot(session: referenceScope, slot: handleStore.bind(target))) }

    func element(_ reference: ElementReference) throws(AutomationError) -> AXUIElement { try scopedElement(reference).element }

    func scopedElement(_ reference: ElementReference) throws(AutomationError) -> ScopedQueryElement {
        let held: ScopedQueryElement? =
            switch reference {
            case .bound(let bound): bound.session == referenceScope ? handleStore.target(in: bound.slot, ownedBy: instance.process) : nil
            case .control(let ref): handleStore.element(ref).flatMap { element in ScopedQueryElement(element, in: instance.process) }
            }
        return switch held {
        case let target?: target
        case nil: throw stale(reference.control)
        }
    }
}
