public import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
internal import CasePathsCore
internal import Concurrency
@unsafe @preconcurrency internal import CoreFoundation
public import CoreGraphics
internal import Encoding
internal import MemberwiseInit
package import OrderedCollections
internal import System

// --- [VALUES] --------------------------------------------------------------------------

package let contentProtectionAttributes: OrderedSet<NSAccessibility.Attribute> = [.subrole, .containsProtectedContent]

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ElementSnapshotRequest: Hashable, Sendable {
    public struct Details: OptionSet, Hashable, Sendable {
        public static let actions = Self(rawValue: 1 << 0)
        public static let settableValue = Self(rawValue: 1 << 1)
        public static let rowCount = Self(rawValue: 1 << 2)
        public static let window = Self(rawValue: 1 << 3)
        public static let actionDescriptions = Self(rawValue: 1 << 4)
        public static let attributeNames = Self(rawValue: 1 << 5)
        public static let parameterizedAttributes = Self(rawValue: 1 << 6)

        private static let named: [String: Self] = [
            "actions": .actions, "settableValue": .settableValue, "rowCount": .rowCount, "window": .window, "actionDescriptions": .actionDescriptions, "attributeNames": .attributeNames,
            "parameterizedAttributes": .parameterizedAttributes
        ]

        public let rawValue: UInt8

        public init(rawValue: UInt8) { self.rawValue = rawValue }

        public init(named names: some Sequence<String>) throws(AccessibilityError) { self.init(try names.map { name throws(AccessibilityError) in try Self.named[name].required() }) }
    }

    public var attributes: [NSAccessibility.Attribute]?
    public var details: Details = []
    public var counting: [NSAccessibility.Attribute] = []
    public var checkingSettable: [NSAccessibility.Attribute] = []
    @Init(.public) private var rolesByAttribute: [NSAccessibility.Attribute: Set<NSAccessibility.Role>] = [:]
    @Init(.public) private var rolesByDetail: [Details: Set<NSAccessibility.Role>] = [:]
    public var retryingOmissions: Bool = false
    public var excludingProtectedContent: Bool = false
    public var excludingActionDescriptions: Set<NSAccessibility.Action> = []

    var protectionAttributes: OrderedSet<NSAccessibility.Attribute> { excludingProtectedContent ? contentProtectionAttributes : [] }

    var requiredAttributes: OrderedSet<NSAccessibility.Attribute> {
        let readsRole = !rolesByAttribute.isEmpty || !rolesByDetail.isEmpty || details.contains(.rowCount)
        return protectionAttributes.union(readsRole ? [.role] : [])
    }

    func applies(_ name: NSAccessibility.Attribute, to role: NSAccessibility.Role?) -> Bool { role.map { rolesByAttribute[name]?.contains($0) ?? true } ?? true }

    func requiring(_ name: NSAccessibility.Attribute) -> Self {
        var request = self
        request.attributes = attributes.map { $0.contains(name) ? $0 : $0 + [name] }
        request.rolesByAttribute[name] = nil
        return request
    }

    func requiresUnscopedRead(after read: AXUIElement.Attributes) -> Bool { attributes?.contains { applies($0, to: read.snapshotRole) && read[$0] == nil } == true }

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
        @Init(default: false) public let truncated: Bool
        @Init(default: [:]) public let referenceErrors: [Int: AccessibilityError]

        public func hash(into hasher: inout Hasher) {
            hasher.combine(name)
            hasher.combine(observation)
            hasher.combine(count)
            hasher.combine(offset)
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
    package let unpositionedReferenceFailures: [Int: [AccessibilityError]]
    let protection: Result<Bool, AccessibilityError>?

    public init(id: Reference, observations: [Field], metadata: ElementMetadata = .init(), referenceFailures: [Int: [AccessibilityError]] = [:]) {
        self.init(id: id, observations: observations, metadata: metadata, unpositioned: referenceFailures, protection: Self.protection(in: observations))
    }

    public init(id: Reference, values: [NSAccessibility.Attribute: AttributeValue<Reference>], metadata: ElementMetadata = .init()) {
        self.init(id: id, observations: Self.fields(values), metadata: metadata)
    }

    init(id: Reference, observations: [Field], metadata: ElementMetadata, unpositioned: [Int: [AccessibilityError]] = [:], protection: Result<Bool, AccessibilityError>?) {
        (self.id, self.observations, self.metadata, unpositionedReferenceFailures, self.protection) = (id, observations, metadata, unpositioned, protection)
        values = Dictionary(observations.map { ($0.name, $0.observation) }) { first, _ in first }.compactMapValues(\.projected)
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

    // --- [PROTECTION]

    public var isProtected: Result<Bool, AccessibilityError> { protection ?? .failure(.missing) }
    public var canDisclose: Bool { isProtected == .success(false) }

    package static func protection(in fields: [Field]) -> Result<Bool, AccessibilityError>? {
        let probes = fields.filter { contentProtectionAttributes.contains($0.name) }
        let answers = probes.map(\.protection)
        return switch answers.first(where: { $0 != .success(false) }) {
        case _ where probes.isEmpty: nil
        case _ where answers.contains(.success(true)): .success(true)
        case let failure?: failure
        case nil: Set(probes.map(\.name)).count == contentProtectionAttributes.count ? .success(false) : .failure(.missing)
        }
    }

    // --- [ATTRIBUTES]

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

    package var windowCandidates: (elements: [Reference], failures: [AccessibilityError]) {
        let names: [NSAccessibility.Attribute] = [.windows, .focusedWindow, .mainWindow]
        let slots = names.flatMap { name in observations.first { $0.name == name }?.elementSlots ?? [.failure(.missing)] }
        return (OrderedSet(slots.compactMap { $0[case: \.success] }).elements, slots.compactMap { $0[case: \.failure] })
    }

    public func text(_ attribute: NSAccessibility.Attribute) -> String? { values.text(attribute) }

    // --- [REFERENCES]

    public var referenceFailures: [Int: [AccessibilityError]] {
        let failures = observations.indices.map { index in (index, observations[index].orderedReferenceErrors + (unpositionedReferenceFailures[index] ?? [])) }
        return Dictionary(uniqueKeysWithValues: failures.filter { !$0.1.isEmpty })
    }

    public func map<Other: Hashable & Sendable>(_ transform: (Reference) -> Other) -> ElementSnapshot<Other> {
        projecting(id: transform(id)) { field in field.projecting(field.observation.map(transform)) }
    }

    package func merging(_ patch: [NSAccessibility.Attribute: AttributeValue<Reference>]) -> Self {
        let known = Set(observations.map(\.name))
        let changed = observations.map { field in
            patch[field.name].map { value in Field(name: field.name, observation: .value(value), count: field.count, offset: field.offset, countError: field.countError) } ?? field
        }
        let fields = changed + Self.fields(patch.filter { name, _ in !known.contains(name) })
        let failures = unpositionedReferenceFailures.filter { index, _ in observations.indices.contains(index) && patch[observations[index].name] == nil }
        let added = Self.protection(in: fields.filter { patch[$0.name] != nil })
        let decision =
            switch (protection, added) {
            case (_, .success(true)?): added
            case (.success(false)?, .failure(let error)?) where error != .missing: added
            case (nil, .failure?): added
            default: protection
            }
        return Self(id: id, observations: fields, metadata: metadata, unpositioned: failures, protection: decision)
    }

    fileprivate func projecting<Other: Hashable & Sendable>(id: Other, _ project: (Field) -> ElementSnapshot<Other>.Field) -> ElementSnapshot<Other> {
        .init(id: id, observations: observations.map(project), metadata: metadata, unpositioned: unpositionedReferenceFailures, protection: protection)
    }

    // --- [OBSERVATIONS]

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(observations)
    }

    private static func fields(_ values: [NSAccessibility.Attribute: AttributeValue<Reference>]) -> [Field] {
        let names = contentProtectionAttributes.elements + Set(values.keys).subtracting(contentProtectionAttributes).sorted { left, right in left.rawValue < right.rawValue }
        return names.compactMap { name in values[name].map { Field(name: name, observation: .value($0)) } }
    }
}

extension ElementSnapshot where Reference == Element {
    public func value<Value: Sendable, Access: Sendable>(
        _ key: KeyPath<Element.Names, Attribute<Value, Access>>, occurrence: Int = 0, file: StaticString = #fileID, line: UInt = #line
    ) throws(AccessibilityError) -> Value {
        let attribute = Element.names[keyPath: key]
        let sample = Result { () throws(AccessibilityError) in
            let matches = observations.indices.lazy.filter { observations[$0].name == attribute.name }
            let index = try (occurrence < 0 ? nil : matches.dropFirst(occurrence).first).required(or: .missing)
            let field = observations[index]
            try (field.error ?? field.orderedReferenceErrors.first ?? unpositionedReferenceFailures[index]?.first)?.raise()
            let value = try field.observation.requiredValue()
            try field.requireCompleteness()
            return value
        }
        return try attribute.decoded(sample.mapError { $0.located(file: file, line: line) }, file: file, line: line).get()
    }
}

extension ElementSnapshot.Field {
    fileprivate var orderedReferenceErrors: [AccessibilityError] { referenceErrors.sorted { left, right in left.key < right.key }.map(\.value) }

    fileprivate var elementSlots: [Result<Reference, AccessibilityError>] {
        func slot(_ value: AttributeValue<Reference>, at index: Int = 0) -> Result<Reference, AccessibilityError> { value.reference.mapError { referenceErrors[index] ?? $0 } }
        let reported = error.map { [Result<Reference, AccessibilityError>.failure($0)] } ?? []
        return switch observation {
        case .value(.list(let items)) where name == .windows: reported + items.enumerated().map { index, item in slot(item, at: index) }
        case .value(let value): reported + [slot(value)]
        case .refused(.noValue) where name != .windows: reported
        default: [.failure(error ?? observation.failure ?? .malformed)]
        }
    }

    fileprivate var protection: Result<Bool, AccessibilityError> {
        switch (name, observation, error) {
        case (.subrole, .value(.text(NSAccessibility.Subrole.secureTextField.rawValue)), _): .success(true)
        case (.containsProtectedContent, .value(let value), _) where value.flag == true: .success(true)
        case (_, _, let error?): .failure(error)
        case (.subrole, .value(.text(let subrole)), nil) where !subrole.isEmpty: .success(false)
        case (.containsProtectedContent, .value(let value), nil) where value.flag == false: .success(false)
        case (_, .refused(.noValue), nil), (_, .refused(.attributeUnsupported), nil): .success(false)
        default: .failure(observation.failure ?? .malformed)
        }
    }

    // --- [PAGES]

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

    fileprivate func requireCompleteness() throws(AccessibilityError) {
        switch observation {
        case .value(.list(let items)):
            try countError?.raise()
            let total = count ?? .max
            try AccessibilityError.require(offset >= 0 && offset <= total && items.count <= total - offset, .malformed)
            try AccessibilityError.require(offset == 0 && (count ?? items.count) == items.count, .incomplete(.array))
        default: break
        }
        try AccessibilityError.require(!truncated, .incomplete(.array))
    }

    // --- [PROJECTIONS]

    func projecting<Other: Hashable & Sendable>(
        _ projected: AttributeObservation<Other>, truncated isCut: Bool = false, referenceErrors errors: [Int: AccessibilityError]? = nil
    ) -> ElementSnapshot<Other>.Field {
        .init(name: name, observation: projected, count: count, offset: offset, error: error, countError: countError, truncated: truncated || isCut, referenceErrors: errors ?? referenceErrors)
    }

    func binding<Other: Hashable & Sendable>(_ bind: (Reference) -> Result<Other, AccessibilityError>?) -> ElementSnapshot<Other>.Field {
        let bound = observation.binding(bind)
        return projecting(bound.observation, referenceErrors: bound.failures)
    }

    func failing(with failure: AccessibilityError) -> Self {
        .init(name: name, observation: observation, count: count, offset: offset, error: failure, countError: countError, truncated: truncated, referenceErrors: referenceErrors)
    }
}

extension ElementSnapshot.Field where Reference == AXElementHandle {
    init(_ name: NSAccessibility.Attribute, answer: AXError, raw: CFTypeRef?, decoding: AttributeDecoding) {
        decoding.beginField()
        let observation = AttributeObservation(answer: answer, raw: raw, decoding: decoding)
        let count = answer == .success ? raw.flatMap { CFArray.decode($0) }.map(CFArrayGetCount) : nil
        self.init(name: name, observation: observation, count: count, truncated: decoding.hasCutField)
    }
}

extension ElementSnapshot<AXElementHandle> {
    func binding(to root: Element) -> @Sendable (Element) -> Result<ElementSnapshot<Element>, AccessibilityError> {
        let captured = root.bindings(for: OrderedSet(observations.lazy.flatMap { $0.observation.projected?.references ?? [] }))
        return { element in
            Result { () throws(AccessibilityError) in
                try element.client.requireOpen()
                let bindings = captured.mapValues { binding in binding.flatMap { target in target == element ? .success(element) : Result(catching: target.receiver).map { _ in target } } }
                let projected = projecting(id: element) { field in field.binding { bindings[$0] } }
                try element.receiver()
                return projected
            }
        }
    }
}

extension AXUIElement {
    enum Sampling<Content> {
        case withheld(Attributes)
        case disclosed(Attributes, confirmation: Attributes?, Content)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AttributeValue {
    var snapshotRole: NSAccessibility.Role? { self[case: \.text].flatMap { $0.isEmpty ? nil : NSAccessibility.Role(rawValue: $0) } }

    var section: ElementSnapshot<Element>.Section? {
        self[case: \.record].map { fields in .init(uniqueID: fields["SectionUniqueID"], description: fields["SectionDescription"]?.string, object: fields["SectionObject"]?.element) }
    }
}

extension NSAccessibility.Role { fileprivate var rowAttribute: NSAccessibility.Attribute { self == .list ? .children : .rows } }

extension AXUIElement.Attributes {
    var snapshotRole: NSAccessibility.Role? { self[.role]?.observation.projected?.snapshotRole }

    var protectionFields: [ElementSnapshot<AXElementHandle>.Field] {
        fields.filter { contentProtectionAttributes.contains($0.name) }.map { field in
            switch (field.name, field.observation) {
            case (.subrole, .value(.text)), (_, .value(.refused)): field
            case (.containsProtectedContent, .value(let value)) where value.flag != nil: field
            case (_, .value): field.projecting(.malformed)
            default: field
            }
        }
    }

    fileprivate func snapshot(of element: AXUIElement, requesting request: ElementSnapshotRequest, metadata: ElementMetadata, confirmation: Self?) -> ElementSnapshot<AXElementHandle> {
        let role = snapshotRole
        let requested = Set(request.attributes ?? fields.map(\.name))
        let visible = fields.filter { requested.contains($0.name) && request.applies($0.name, to: role) || request.protectionAttributes.contains($0.name) }.map { field in
            let sampled = confirmation?[field.name] ?? field
            let counted = metadata.counts[field.name]
            return ElementSnapshot<AXElementHandle>.Field(
                name: field.name, observation: sampled.observation, count: counted?[case: \.success] ?? sampled.count, error: sampled.error, countError: counted?[case: \.failure],
                truncated: sampled.truncated)
        }
        return .init(id: AXElementHandle(element), observations: visible, metadata: metadata, protection: ElementSnapshot.protection(in: (confirmation ?? self).fields))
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
                let binding = Result { () throws(AccessibilityError) in
                    try AccessibilityError.checkCancellation()
                    let bound = try client.bind(handle.element)
                    try AccessibilityError.require(bound == self || handle.element != element, .noSuchProcess)
                    return bound == self ? self : bound
                }
                return (handle, binding)
            })
    }
}

extension AXUIElement {

    // --- [PROTECTION]

    package func isTextProtected() throws(AccessibilityError) -> Bool { try protection().isProtected() }

    package func unprotected<Value>(call: AccessibilityCall = .read, _ operation: () throws(AccessibilityError) -> Value) throws(AccessibilityError) -> Value? {
        let isClear = try !isTextProtected()
        let value = isClear ? Optional.some(try operation()) : nil
        let isWithdrawn = isClear && call == .read ? try isTextProtected() : false
        return isWithdrawn ? nil : value
    }

    func sampled<Scope, Content>(
        protecting isProtecting: Bool, decoding: AttributeDecoding = .init(), reading read: (_ opening: Attributes?) throws(AccessibilityError) -> (Attributes, Scope),
        extending extend: (Attributes, Scope) throws(AccessibilityError) -> (content: Content, isExtended: Bool)
    ) throws(AccessibilityError) -> Sampling<Content> {
        func withheld(_ batch: Attributes) throws(AccessibilityError) -> Attributes? {
            let claim = isProtecting ? Result(catching: batch.isProtected) : .success(false)
            try AccessibilityError.require(claim[case: \.failure]?.cause != .cancelled, .cancelled)
            return claim == .success(false) ? nil : batch
        }
        let opening = isProtecting ? protection(decoding: decoding) : nil
        switch try opening.flatMap(withheld) {
        case let evidence?: return .withheld(evidence)
        case nil: break
        }
        let (batch, scope) = try read(opening)
        switch try withheld(batch) {
        case let evidence?: return .withheld(evidence)
        case nil:
            let (content, isExtended) = try extend(batch, scope)
            let closing = isProtecting && (isExtended || batch.isSupplemented) ? protection(decoding: decoding) : nil
            return try closing.flatMap(withheld).map(Sampling<Content>.withheld) ?? .disclosed(batch, confirmation: closing, content)
        }
    }

    private func protection(decoding: AttributeDecoding = .init()) -> Attributes { attributes(contentProtectionAttributes.elements, required: Set(contentProtectionAttributes), decoding: decoding) }

    // --- [SNAPSHOTS]

    func snapshot(
        requesting request: ElementSnapshotRequest, knownRole: NSAccessibility.Role? = nil
    ) throws(AccessibilityError) -> (element: ElementSnapshot<AXElementHandle>, role: NSAccessibility.Role??) {
        let required = request.requiredAttributes
        let recovery = AttributeRecovery(retryingOmissions: request.retryingOmissions, protecting: request.excludingProtectedContent)
        let sampling = try sampled(
            protecting: request.excludingProtectedContent,
            reading: { opening throws(AccessibilityError) -> (Attributes, [NSAccessibility.Attribute]?) in
                let advertised = request.attributes == nil ? try attributeNames() : nil
                let names = advertised ?? request.attributes?.filter { request.applies($0, to: knownRole) } ?? []
                let probe = names.allSatisfy(required.contains) && required == request.protectionAttributes ? opening : nil
                let batch = probe ?? attributes(names + required.subtracting(names), recovery: recovery, required: Set(required), advertised: advertised)
                return (try batch.answered(), advertised)
            },
            extending: { batch, advertised -> (content: ElementMetadata, isExtended: Bool) in
                let metadata = request.requiresUnscopedRead(after: batch) ? ElementMetadata() : snapshotMetadata(for: request, from: batch, advertised: advertised).metadata
                return (metadata, metadata != ElementMetadata())
            })
        try AccessibilityError.checkCancellation()
        switch sampling {
        case .withheld(let evidence):
            let fields = try evidence.answered().protectionFields
            return (ElementSnapshot(id: AXElementHandle(self), observations: fields, metadata: .init(), protection: ElementSnapshot.protection(in: fields)), .some(nil))
        case .disclosed(let batch, _, _) where request.requiresUnscopedRead(after: batch): return try snapshot(requesting: request)
        case .disclosed(let batch, let confirmation, let metadata):
            return (batch.snapshot(of: self, requesting: request, metadata: metadata, confirmation: confirmation), batch[.role] == nil ? nil : .some(batch.snapshotRole))
        }
    }

    package func snapshotMetadata(
        for request: ElementSnapshotRequest, from batch: Attributes, limit: Int = .max, advertised: [NSAccessibility.Attribute]? = nil, excluding: Set<NSAccessibility.Attribute> = []
    ) -> (metadata: ElementMetadata, truncated: Bool) {
        let role = batch.snapshotRole
        let details = request.details(for: role)
        func requested<Value>(_ selection: ElementSnapshotRequest.Details, _ read: () throws(AccessibilityError) -> Value) -> Result<Value, AccessibilityError>? {
            details.isDisjoint(with: selection) ? nil : Result(catching: read)
        }
        func page<Value>(_ result: Result<[Value], AccessibilityError>?) -> Result<[Value], AccessibilityError>? { result?.map { Array($0.prefix(limit)) } }
        let attributes = requested(.attributeNames) { () throws(AccessibilityError) in
            let available =
                switch advertised {
                case let names?: names
                case nil: try attributeNames()
                }
            return OrderedSet(available).subtracting(excluding).sorted { left, right in left.rawValue < right.rawValue }
        }
        let parameters = requested(.parameterizedAttributes) { () throws(AccessibilityError) in try parameterizedAttributes().sorted { left, right in left.rawValue < right.rawValue } }
        let offered = requested([.actions, .actionDescriptions]) { () throws(AccessibilityError) in try OrderedSet(actions()).elements }
        let names = page(offered)
        let lengths = [attributes?[case: \.success]?.count, parameters?[case: \.success]?.count, offered?[case: \.success]?.count]
        let described = details.contains(.actionDescriptions) ? names?[case: \.success]?.filter { !request.excludingActionDescriptions.contains($0) } : nil
        let counts = Dictionary(uniqueKeysWithValues: OrderedSet(request.counting).map { name in (name, Result { () throws(AccessibilityError) in try attributeCount(name) }) })
        let writable = OrderedSet(request.checkingSettable).union(details.contains(.settableValue) ? [.value] : [])
        let collection: NSAccessibility.Attribute = role?.rowAttribute ?? .rows
        let reported = collection == .rows ? batch[.rowCount]?.observation.projected?.index : nil
        let metadata = ElementMetadata(
            actions: names,
            descriptions: described.map { actions in Dictionary(uniqueKeysWithValues: actions.map { action in (action, Result { () throws(AccessibilityError) in try description(of: action) }) }) },
            attributeNames: page(attributes), parameterizedAttributeNames: page(parameters), window: requested(.window) { () throws(AccessibilityError) in try drawingWindow() },
            writability: Dictionary(uniqueKeysWithValues: writable.map { name in (name, Result { () throws(AccessibilityError) in try isSettable(name) }) }), counts: counts,
            rowCount: details.contains(.rowCount) ? reported.map(Result.success) ?? counts[collection] ?? Result { () throws(AccessibilityError) in try attributeCount(collection) } : nil)
        return (metadata, lengths.contains { ($0 ?? 0) > limit })
    }

    // --- [PAGES]

    package static func isCollection(_ name: NSAccessibility.Attribute) -> Bool { Element.Names.arrayAttributes.contains(name) }

    package func observedField(_ name: NSAccessibility.Attribute, offset: Int, limit: Int?, decoding: AttributeDecoding) -> ElementSnapshot<AXElementHandle>.Field {
        let count = limit.map { _ in Result { () throws(AccessibilityError) in try attributeCount(name) } }
        let (total, countError) = (count?[case: \.success], count?[case: \.failure])
        let start = limit.map { _ in min(max(0, offset), total ?? .max) } ?? 0
        func counted(_ field: ElementSnapshot<AXElementHandle>.Field, error: AccessibilityError? = nil) -> ElementSnapshot<AXElementHandle>.Field {
            .init(
                name: name, observation: field.observation, count: field.count ?? total ?? field.observation.projected?.element.map { _ in 1 }, offset: start, error: error, countError: countError,
                truncated: field.truncated)
        }
        do throws(AccessibilityError) {
            switch (limit, countError?.cause) {
            case (nil, _): return counted(try observeField(name, decoding: decoding))
            case (_, .accessibility(let status)?) where status.code == .noValue: throw .accessibility(status)
            case (let width?, let cause?) where width <= 0 && cause.isAbsent: throw cause
            case (_, let cause?) where [.cancelled, .noSuchProcess, .notOpen, .system(.timedOut)].contains(cause): throw cause
            case (let width?, _):
                let length = min(max(0, width), decoding.arrayLimit, (total ?? .max) - start)
                switch length {
                case 0: return counted(.init(name: name, observation: .value(.list(values: []))))
                case _ where !decoding.admitsPage(): return counted(.init(name: name, observation: .value(.truncated), truncated: true))
                default:
                    let field = try page(name, in: start..<(start + length), decoding: decoding)
                    _ = try field.observation.requiredValue()
                    return counted(field)
                }
            }
        } catch { return counted(.init(name: name, observation: .init(error)), error: error) }
    }
}
