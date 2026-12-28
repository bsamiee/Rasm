public import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import CasePathsCore
internal import Concurrency
public import CoreGraphics
internal import MemberwiseInit
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

public struct ElementSnapshotRequest: Hashable, Sendable {
    public struct Details: OptionSet, Hashable, Sendable {
        public static let actions = Self(rawValue: 1 << 0)
        public static let settableValue = Self(rawValue: 1 << 1)
        public static let rowCount = Self(rawValue: 1 << 2)
        public static let window = Self(rawValue: 1 << 3)
        public static let actionDescriptions = Self(rawValue: 1 << 4)
        public static let attributeNames = Self(rawValue: 1 << 5)
        public static let parameterizedAttributes = Self(rawValue: 1 << 6)

        public let rawValue: UInt8

        public init(rawValue: UInt8) { self.rawValue = rawValue }
    }

    public var attributes: [NSAccessibility.Attribute]
    public var details: Details
    public var retryingOmissions: Bool
    public var excludingProtectedContent = false
    public var counting: [NSAccessibility.Attribute] = []
    public var checkingSettable: [NSAccessibility.Attribute] = []
    public var excludingActionDescriptions: Set<NSAccessibility.Action> = []
    private let rolesByAttribute: [NSAccessibility.Attribute: Set<NSAccessibility.Role>]
    private let rolesByDetail: [Details: Set<NSAccessibility.Role>]

    public init(
        attributes: [NSAccessibility.Attribute], details: Details = [], counting: [NSAccessibility.Attribute] = [], checkingSettable: [NSAccessibility.Attribute] = [], retryingOmissions: Bool = false,
        excludingProtectedContent: Bool = false
    ) {
        self.init(attributes: attributes, details: details, rolesByAttribute: [:], rolesByDetail: [:], retryingOmissions: retryingOmissions)
        self.counting = counting
        self.checkingSettable = checkingSettable
        self.excludingProtectedContent = excludingProtectedContent
    }

    package init(
        attributes: [NSAccessibility.Attribute], details: Details, rolesByAttribute: [NSAccessibility.Attribute: Set<NSAccessibility.Role>], rolesByDetail: [Details: Set<NSAccessibility.Role>],
        retryingOmissions: Bool = false
    ) { (self.attributes, self.details, self.rolesByAttribute, self.rolesByDetail, self.retryingOmissions) = (attributes, details, rolesByAttribute, rolesByDetail, retryingOmissions) }

    fileprivate var hasRoleProfiles: Bool { !rolesByAttribute.isEmpty || !rolesByDetail.isEmpty }

    func attributes(for role: NSAccessibility.Role?) -> [NSAccessibility.Attribute] { role.map { role in attributes.filter { name in rolesByAttribute[name]?.contains(role) ?? true } } ?? attributes }

    func requiresUnscopedRead(after read: AXUIElement.Attributes) -> Bool { !attributes(for: read.snapshotRole).allSatisfy { read.observations[$0] != nil } }

    fileprivate func details(for role: NSAccessibility.Role?) -> Details {
        role.map { current in rolesByDetail.lazy.filter { _, roles in !roles.contains(current) }.reduce(details) { remaining, excluded in remaining.subtracting(excluded.key) } } ?? details
    }
}

@MemberwiseInit(.public) public struct ElementMetadata: Equatable, Sendable {
    public var actions: Result<[NSAccessibility.Action], AccessibilityError>? = nil
    public var descriptions: [NSAccessibility.Action: Result<String?, AccessibilityError>]? = nil
    public var attributeNames: Result<[NSAccessibility.Attribute], AccessibilityError>? = nil
    public var parameterizedAttributeNames: Result<[NSAccessibility.ParameterizedAttribute], AccessibilityError>? = nil
    public var window: Result<CGWindowID?, AccessibilityError>? = nil
    public var writability: [NSAccessibility.Attribute: Result<Bool, AccessibilityError>] = [:]
    public var counts: [NSAccessibility.Attribute: Result<Int, AccessibilityError>] = [:]
    public var rowCount: Result<Int, AccessibilityError>? = nil
    public var settable: Result<Bool, AccessibilityError>? { writability[.value] }

    package var failures: [AccessibilityError] {
        let fields = [actions?[case: \.failure], attributeNames?[case: \.failure], parameterizedAttributeNames?[case: \.failure], window?[case: \.failure], rowCount?[case: \.failure]]
        return fields.compactMap(\.self) + (descriptions?.values.compactMap { $0[case: \.failure] } ?? []) + writability.values.compactMap { $0[case: \.failure] }
            + counts.values.compactMap { $0[case: \.failure] }
    }
}

public struct ElementSnapshot<Reference: Hashable & Sendable>: Identifiable, Hashable, Sendable {
    @MemberwiseInit(.public) public struct Field: Hashable, Sendable {
        public let name: NSAccessibility.Attribute
        public let observation: AttributeObservation<Reference>
        @Init(default: nil) public let count: Int?
        @Init(default: 0) public let offset: Int
        @Init(default: nil) public let error: AccessibilityError?
        @Init(default: nil) public let countError: AccessibilityError?

        public func hash(into hasher: inout Hasher) {
            hasher.combine(name)
            hasher.combine(observation)
            hasher.combine(count)
            hasher.combine(offset)
        }

        fileprivate var protectsContent: Bool {
            switch (error, name, observation) {
            case (nil, .subrole, .value(.text(let value))): value.isEmpty || value == NSAccessibility.Subrole.secureTextField.rawValue
            case (nil, .containsProtectedContent, .value(let value)): value.flag ?? true
            case (nil, _, .refused(.attributeUnsupported)), (nil, _, .refused(.noValue)): false
            default: true
            }
        }
    }

    public struct Section: Hashable, Sendable {
        public let uniqueID: AttributeValue<Reference>?
        public let description: String?
        public let object: Reference?
    }

    public let id: Reference
    public let observations: [Field]
    public let values: [NSAccessibility.Attribute: AttributeValue<Reference>]
    public let metadata: ElementMetadata
    public let referenceFailures: [Int: [AccessibilityError]]

    public init(id: Reference, observations: [Field], metadata: ElementMetadata = .init(), referenceFailures: [Int: [AccessibilityError]] = [:]) {
        (self.id, self.observations, self.metadata, self.referenceFailures) = (id, observations, metadata, referenceFailures)
        values = Dictionary(observations.map { ($0.name, $0.observation) }) { first, _ in first }.compactMapValues(\.projected)
    }

    public init(
        id: Reference, values: [NSAccessibility.Attribute: AttributeValue<Reference>] = [:], actions: [NSAccessibility.Action]? = nil, window: CGWindowID? = nil,
        descriptions: [NSAccessibility.Action: String]? = nil, settable: Bool? = nil, rows: Int? = nil
    ) {
        self.init(
            id: id, observations: Self.fields(values),
            metadata: .init(
                actions: actions.map { .success($0) }, descriptions: descriptions?.mapValues { .success($0) }, window: window.map { .success($0) },
                writability: settable.map { [.value: .success($0)] } ?? [:], rowCount: rows.map { .success($0) }))
    }

    // --- [METADATA]

    public var actions: [NSAccessibility.Action] { metadata.actions?[case: \.success] ?? [] }
    public var window: CGWindowID? { metadata.window?[case: \.success] }
    public var descriptions: [NSAccessibility.Action: String] { metadata.descriptions?.compactMapValues { $0[case: \.success] } ?? [:] }
    public var settable: Bool? { metadata.settable?[case: \.success] }
    public var rows: Int? {
        let collection: NSAccessibility.Attribute = role?.rowAttribute ?? .rows
        let counted = metadata.counts[collection]?[case: \.success] ?? observations.first { $0.name == collection }?.count
        return switch (metadata.rowCount, collection) {
        case (let sampled?, _): sampled[case: \.success]
        case (nil, .rows): values[.rowCount]?.index ?? counted
        default: counted
        }
    }

    // --- [ATTRIBUTES]

    public var canDisclose: Bool { Self.canDisclose(observations, allowingUnspecified: false) }

    static func canDisclose(_ fields: [Field], allowingUnspecified: Bool) -> Bool {
        let evidence = fields.filter { contentProtectionAttributes.contains($0.name) }
        return evidence.isEmpty && allowingUnspecified || Set(evidence.map(\.name)).count == contentProtectionAttributes.count && !evidence.contains(where: \.protectsContent)
    }

    public var role: NSAccessibility.Role? { values[.role]?.snapshotRole }
    public var subrole: NSAccessibility.Subrole? { values.subrole }
    public var frame: CGRect? { values.frame }
    public var activation: CGPoint? { values[.activationPoint]?.point }
    public var children: [Reference] { values[.children]?.elements ?? [] }
    public var sections: [Section] { values[.sections]?.list?.compactMap(\.section) ?? [] }

    public var opensPopup: Bool {
        switch role {
        case .menuBarItem, .popUpButton, .menuButton: true
        default: values[.hasPopup]?.flag == true
        }
    }

    public func text(_ attribute: NSAccessibility.Attribute) -> String? { values.text(attribute) }

    // --- [OBSERVATIONS]

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(observations)
    }

    private static func fields(_ values: [NSAccessibility.Attribute: AttributeValue<Reference>]) -> [Field] {
        values.sorted { left, right in left.key.rawValue < right.key.rawValue }.map { name, value in Field(name: name, observation: .value(value)) }
    }

    public func map<Other: Hashable & Sendable>(_ transform: (Reference) -> Other) -> ElementSnapshot<Other> {
        projecting(id: transform(id), failures: referenceFailures) { observation in observation.map(transform) }
    }

    fileprivate func projecting<Other: Hashable & Sendable>(
        id: Other, failures: [Int: [AccessibilityError]], _ project: (AttributeObservation<Reference>) -> AttributeObservation<Other>
    ) -> ElementSnapshot<Other> {
        ElementSnapshot<Other>(id: id, observations: observations.map { field in field.projecting(project(field.observation)) }, metadata: metadata, referenceFailures: failures)
    }

    package func merging(_ patch: [NSAccessibility.Attribute: AttributeValue<Reference>]) -> Self {
        let known = Set(observations.map(\.name))
        let changed = observations.map { field in
            patch[field.name].map { value in Field(name: field.name, observation: .value(value), count: field.count, offset: field.offset, countError: field.countError) } ?? field
        }
        return Self(
            id: id, observations: changed + Self.fields(patch.filter { name, _ in !known.contains(name) }), metadata: metadata,
            referenceFailures: referenceFailures.filter { index, _ in observations.indices.contains(index) && patch[observations[index].name] == nil })
    }
}

extension ElementSnapshot.Field {
    public func nextOffset(requesting limit: Int) -> Int? {
        let slots = observation.projected?.list?.count ?? 0
        let (next, overflow) = offset.addingReportingOverflow(slots)
        return switch (count, countError) {
        case _ where error != nil || offset < 0 || slots == 0 || slots > limit || overflow: nil
        case (let total?, _) where next < total: next
        case (nil, .some) where slots == limit && next < .max: next
        default: nil
        }
    }

    func projecting<Other: Hashable & Sendable>(_ projected: AttributeObservation<Other>) -> ElementSnapshot<Other>.Field {
        .init(name: name, observation: projected, count: count, offset: offset, error: error, countError: countError)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AttributeValue {
    var snapshotRole: NSAccessibility.Role? {
        switch self {
        case .text(let role) where !role.isEmpty: NSAccessibility.Role(rawValue: role)
        default: nil
        }
    }

    var section: ElementSnapshot<Element>.Section? {
        self[case: \.record].map { fields in .init(uniqueID: fields["SectionUniqueID"], description: fields["SectionDescription"]?.string, object: fields["SectionObject"]?.element) }
    }
}

extension NSAccessibility.Role {
    fileprivate var rowAttribute: NSAccessibility.Attribute {
        switch self {
        case .list: .children
        default: .rows
        }
    }
}

extension AXUIElement.Attributes {
    var snapshotRole: NSAccessibility.Role? { observations[.role]?.projected?.snapshotRole }

    var protectionFields: [ElementSnapshot<AXElementHandle>.Field] {
        ordered.filter { contentProtectionAttributes.contains($0.name) }.map { name, observation in
            let evidence: AttributeObservation<AXElementHandle> =
                switch (name, observation) {
                case (.subrole, .value(.text)), (_, .value(.refused)): observation
                case (.containsProtectedContent, .value(let value)) where value.flag != nil: observation
                case (_, .value): .malformed
                default: observation
                }
            return ElementSnapshot<AXElementHandle>.Field(name: name, observation: evidence, error: slotErrors[name])
        }
    }

    fileprivate func snapshot(of element: AXUIElement, requesting request: ElementSnapshotRequest, metadata: ElementMetadata, evidence: Self?) -> ElementSnapshot<AXElementHandle> {
        let projected = Set(request.attributes(for: snapshotRole))
        let visible = ordered.filter { projected.contains($0.name) || request.excludingProtectedContent && contentProtectionAttributes.contains($0.name) }
        let fields = visible.map { name, observation in
            ElementSnapshot<AXElementHandle>.Field(
                name: name, observation: evidence?.observations[name] ?? observation, count: metadata.counts[name]?[case: \.success],
                error: (evidence?.observations[name] == nil ? slotErrors[name] : evidence?.slotErrors[name]), countError: metadata.counts[name]?[case: \.failure])
        }
        return .init(id: AXElementHandle(element), observations: fields, metadata: metadata)
    }
}

extension Element {
    public func snapshot(
        _ request: ElementSnapshotRequest, priority: AccessibilityClient.Priority = .medium, timeout: Duration? = nil, file: StaticString = #fileID, line: UInt = #line
    ) async throws(AccessibilityError) -> ElementSnapshot<Element> {
        try await client.snapshots([(element: self, request: request)], priority: priority, timeout: timeout, file: file, line: line)[0].get()
    }

    func bindings(for references: OrderedSet<AXElementHandle>) -> [AXElementHandle: Result<Element, AccessibilityError>] {
        Dictionary(
            uniqueKeysWithValues: references.map { handle in
                (
                    handle,
                    Result { () throws(AccessibilityError) in
                        try AccessibilityError.checkCancellation()
                        let bound = try client.bind(handle.element)
                        switch bound {
                        case self: return self
                        case _ where handle.element == element: throw .noSuchProcess
                        default: return bound
                        }
                    }
                )
            })
    }
}

extension ElementSnapshot where Reference == AXElementHandle {
    func binding(to root: Element) -> @Sendable (Element) -> Result<ElementSnapshot<Element>, AccessibilityError> {
        let references = observations.map { $0.observation.projected?.references ?? [] }
        let captured = root.bindings(for: OrderedSet(references.joined()))
        return { element in
            Result { () throws(AccessibilityError) in
                try element.client.requireOpen()
                let bindings = captured.mapValues { binding in
                    binding.flatMap { target in
                        switch target {
                        case element: .success(element)
                        default: Result(catching: target.receiver).map { _ in target }
                        }
                    }
                }
                let failures = Dictionary(
                    uniqueKeysWithValues: references.enumerated().compactMap { index, handles -> (Int, [AccessibilityError])? in
                        let errors = handles.compactMap { bindings[$0]?[case: \.failure] }
                        return errors.first.map { _ in (index, errors) }
                    })
                let projected = projecting(id: element, failures: failures) { observation in observation.resolving { bindings[$0]?[case: \.success] } }
                _ = try element.receiver()
                return projected
            }
        }
    }
}

extension AXUIElement {
    func snapshot(
        requesting request: ElementSnapshotRequest, knownRole: NSAccessibility.Role? = nil, until deadline: ContinuousClock.Instant? = nil
    ) throws(AccessibilityError) -> (element: ElementSnapshot<AXElementHandle>, role: AttributeObservation<AXElementHandle>?) {
        let scoped = request.attributes(for: knownRole)
        let (protection, evidence): (OrderedSet<NSAccessibility.Attribute>, [NSAccessibility.Attribute]) =
            switch request.excludingProtectedContent {
            case true: (contentProtectionAttributes, scoped.filter(contentProtectionAttributes.contains))
            case false: ([], [])
            }
        let required: OrderedSet<NSAccessibility.Attribute> =
            switch request.hasRoleProfiles || request.details.contains(.rowCount) {
            case true: protection.union([.role])
            case false: protection
            }
        let recovery = AttributeRecovery(retryingOmissions: request.retryingOmissions, protecting: request.excludingProtectedContent)
        func read(_ names: [NSAccessibility.Attribute], requiring required: OrderedSet<NSAccessibility.Attribute>) throws(AccessibilityError) -> (batch: Attributes, withheld: Bool) {
            let batch = try ProcessRequests.sample(until: deadline) { () throws(AccessibilityError) in
                try attributes(names + required.subtracting(names), recovery: recovery, required: Set(required), until: deadline).answered()
            }
            return (batch, request.excludingProtectedContent && Result(catching: batch.isProtected) != .success(false))
        }

        let probe: (batch: Attributes, withheld: Bool)? =
            switch request.excludingProtectedContent {
            case true where required != protection || evidence.count != scoped.count: try read(evidence, requiring: protection)
            default: nil
            }
        let initial =
            switch probe {
            case let probe? where probe.withheld: probe
            default: try read(scoped, requiring: required)
            }
        let (batch, withheld) =
            switch !initial.withheld && request.requiresUnscopedRead(after: initial.batch) {
            case true: try read(request.attributes, requiring: required)
            case false: initial
            }
        let metadata: ElementMetadata =
            switch withheld {
            case true: .init()
            case false: snapshotMetadata(for: request, from: batch, until: deadline).metadata
            }
        let final: (batch: Attributes, withheld: Bool)? =
            switch request.excludingProtectedContent && !withheld {
            case true where metadata != .init() || batch.supplementedContent: try read(evidence, requiring: protection)
            default: nil
            }
        try AccessibilityError.checkCancellation()
        return switch final?.withheld ?? withheld {
        case true: (.init(id: AXElementHandle(self), observations: (final?.batch ?? batch).protectionFields), nil)
        case false: (batch.snapshot(of: self, requesting: request, metadata: metadata, evidence: final?.batch), batch.observations[.role])
        }
    }

    package func snapshotMetadata(
        for request: ElementSnapshotRequest, from batch: Attributes, until deadline: ContinuousClock.Instant?, limit: Int = .max, advertised: [NSAccessibility.Attribute]? = nil,
        excluding: Set<NSAccessibility.Attribute> = []
    ) -> (metadata: ElementMetadata, truncated: Bool) {
        let role = batch.snapshotRole
        let details = request.details(for: role)
        func sample<Value>(_ read: () throws(AccessibilityError) -> Value) -> Result<Value, AccessibilityError> {
            Result { () throws(AccessibilityError) in try ProcessRequests.sample(until: deadline, read) }
        }
        func requested<Value>(_ selection: ElementSnapshotRequest.Details, _ read: () throws(AccessibilityError) -> Value) -> Result<Value, AccessibilityError>? {
            switch details.isDisjoint(with: selection) {
            case true: nil
            case false: sample(read)
            }
        }
        func page<Value>(_ result: Result<[Value], AccessibilityError>?) -> Result<[Value], AccessibilityError>? { result?.map { Array($0.prefix(limit)) } }
        let attributes = requested(.attributeNames) { () throws(AccessibilityError) in
            let available =
                switch advertised {
                case let names?: names
                case nil: try attributeNames(until: deadline)
                }
            return OrderedSet(available).subtracting(excluding).sorted { left, right in left.rawValue < right.rawValue }
        }
        let parameters = requested(.parameterizedAttributes) { () throws(AccessibilityError) in try parameterizedAttributes(until: deadline).sorted { left, right in left.rawValue < right.rawValue } }
        let offered = requested([.actions, .actionDescriptions]) { () throws(AccessibilityError) in try OrderedSet(actions(until: deadline)).elements }
        let names = page(offered)
        let lengths = [attributes?[case: \.success]?.count, parameters?[case: \.success]?.count, offered?[case: \.success]?.count]
        let descriptions: [NSAccessibility.Action: Result<String?, AccessibilityError>]? =
            switch (details.contains(.actionDescriptions), names) {
            case (true, .success(let actions)?): actionDescriptions(for: actions, excluding: request.excludingActionDescriptions, until: deadline)
            default: nil
            }
        let counts = Dictionary(uniqueKeysWithValues: OrderedSet(request.counting).map { name in (name, sample { () throws(AccessibilityError) in try attributeCount(name, until: deadline) }) })
        let writable = OrderedSet(request.checkingSettable).union([NSAccessibility.Attribute.value].filter { _ in details.contains(.settableValue) })
        let writability = Dictionary(uniqueKeysWithValues: writable.map { name in (name, sample { () throws(AccessibilityError) in try isSettable(name, until: deadline) }) })
        let collection: NSAccessibility.Attribute = role?.rowAttribute ?? .rows
        let rowCount: Result<Int, AccessibilityError>? =
            switch (details.contains(.rowCount), collection, batch.observations[.rowCount]?.projected?.index, counts[collection]) {
            case (false, _, _, _): nil
            case (true, .rows, let reported?, _): .success(reported)
            case (true, _, _, let count?): count
            case (true, _, _, nil): sample { () throws(AccessibilityError) in try attributeCount(collection, until: deadline) }
            }
        let metadata = ElementMetadata(
            actions: names, descriptions: descriptions, attributeNames: page(attributes), parameterizedAttributeNames: page(parameters),
            window: requested(.window) { () throws(AccessibilityError) in
                let drawing = try drawingWindow(until: deadline)
                try drawing.answer.check(process: process)
                return drawing.window
            }, writability: writability, counts: counts, rowCount: rowCount)
        return (metadata, lengths.contains { ($0 ?? 0) > limit })
    }
}
