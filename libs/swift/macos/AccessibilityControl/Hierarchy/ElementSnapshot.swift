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
    public enum Detail: String, Decodable, Sendable { case actions, settableValue, rowCount, window, actionDescriptions, attributeNames, parameterizedAttributes }

    public var attributes: [NSAccessibility.Attribute]?
    public var details: Set<Detail> = []
    public var counting: [NSAccessibility.Attribute] = []
    public var checkingSettable: [NSAccessibility.Attribute] = []
    @Init(.public) private var rolesByAttribute: [NSAccessibility.Attribute: Set<NSAccessibility.Role>] = [:]
    @Init(.public) fileprivate var rolesByDetail: [Detail: Set<NSAccessibility.Role>] = [:]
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
        let fields = [actions?.failure, attributeNames?.failure, parameterizedAttributeNames?.failure, window?.failure, rowCount?.failure]
        return fields.compactMap(\.self) + (descriptions?.values.compactMap(\.failure) ?? []) + writability.values.compactMap(\.failure) + counts.values.compactMap(\.failure)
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
        values = Dictionary(observations.lazy.map { ($0.name, $0.observation) }) { first, _ in first }.compactMapValues(\.projected)
    }

    // --- [METADATA]

    public var actions: [NSAccessibility.Action] { metadata.actions?.success ?? [] }
    public var window: CGWindowID? { metadata.window?.success.flatMap(\.self) }
    public var descriptions: [NSAccessibility.Action: String] { metadata.descriptions?.compactMapValues { $0.success.flatMap(\.self) } ?? [:] }
    public var settable: Bool? { metadata.settable?.success }

    public var rows: Int? {
        let collection: NSAccessibility.Attribute = role?.rowAttribute ?? .rows
        let counted = metadata.counts[collection]?.success ?? observations.first { $0.name == collection }?.count
        return switch (metadata.rowCount, collection) {
        case (let sampled?, _): sampled.success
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
        case nil: contentProtectionAttributes.isSubset(of: probes.lazy.map(\.name)) ? .success(false) : .failure(.missing)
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
        return (OrderedSet(slots.compactMap(\.success)).elements, slots.compactMap(\.failure))
    }

    public func text(_ attribute: NSAccessibility.Attribute) -> String? { values.text(attribute) }

    // --- [REFERENCES]

    public var referenceFailures: [Int: [AccessibilityError]] {
        Dictionary(
            uniqueKeysWithValues: observations.enumerated().compactMap { index, field in
                let failures = field.orderedReferenceErrors + (unpositionedReferenceFailures[index] ?? [])
                return failures.isEmpty ? nil : (index, failures)
            })
    }

    public func map<Other: Hashable & Sendable>(_ transform: (Reference) -> Other) -> ElementSnapshot<Other> {
        projecting(id: transform(id)) { field in field.projecting(field.observation.map(transform)) }
    }

    package func merging(_ patch: [NSAccessibility.Attribute: AttributeValue<Reference>]) -> Self {
        let known = Set(observations.lazy.map(\.name))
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
        let names = contentProtectionAttributes.elements + values.keys.filter { !contentProtectionAttributes.contains($0) }.sorted { left, right in left.rawValue < right.rawValue }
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
            try (field.error ?? field.referenceErrors.min { left, right in left.key < right.key }?.value ?? unpositionedReferenceFailures[index]?.first)?.raise()
            let value = try field.observation.requiredValue()
            try field.requireCompleteness()
            return value
        }
        return try attribute.decoded(sample, file: file, line: line).get()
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

    package func projecting<Other: Hashable & Sendable>(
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
        fields.lazy.filter { contentProtectionAttributes.contains($0.name) }.map { field in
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
        let requested = request.attributes.map { Set($0) }
        let probes = request.protectionAttributes
        let visible = fields.lazy.filter { probes.contains($0.name) || requested?.contains($0.name) != false && request.applies($0.name, to: role) }
        let observations: [ElementSnapshot<AXElementHandle>.Field] = visible.map { field in
            let sampled = confirmation?[field.name] ?? field
            let counted = metadata.counts[field.name]
            return .init(name: field.name, observation: sampled.observation, count: counted?.success ?? sampled.count, error: sampled.error, countError: counted?.failure, truncated: sampled.truncated)
        }
        return .init(id: AXElementHandle(element), observations: observations, metadata: metadata, protection: ElementSnapshot.protection(in: (confirmation ?? self).fields))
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
            try AccessibilityError.require(claim.failure?.cause != .cancelled, .cancelled)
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
            return try closing.flatMap(withheld).map { .withheld($0) } ?? .disclosed(batch, confirmation: closing, content)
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
                let requested = advertised ?? request.attributes?.filter { request.applies($0, to: knownRole) } ?? []
                let names = requested + required.subtracting(requested)
                let probe = names == contentProtectionAttributes.elements ? opening : nil
                let batch = probe ?? attributes(names, recovery: recovery, required: Set(required), advertised: advertised)
                return (try batch.answered(), advertised)
            },
            extending: { batch, advertised -> (content: ElementMetadata?, isExtended: Bool) in
                let needsRead = request.attributes?.contains { batch[$0] == nil && request.applies($0, to: batch.snapshotRole) } == true
                let metadata = needsRead ? nil : snapshotMetadata(for: request, from: batch, advertised: advertised).metadata
                return (metadata, !needsRead && metadata != ElementMetadata())
            })
        try AccessibilityError.checkCancellation()
        switch sampling {
        case .withheld(let evidence):
            let fields = try evidence.answered().protectionFields
            return (ElementSnapshot(id: AXElementHandle(self), observations: fields, metadata: .init(), protection: ElementSnapshot.protection(in: fields)), .some(nil))
        case .disclosed(_, _, nil): return try snapshot(requesting: request)
        case .disclosed(let batch, let confirmation, let metadata?):
            return (batch.snapshot(of: self, requesting: request, metadata: metadata, confirmation: confirmation), batch[.role] == nil ? nil : .some(batch.snapshotRole))
        }
    }

    package func snapshotMetadata(
        for request: ElementSnapshotRequest, from batch: Attributes, limit: Int = .max, advertised: [NSAccessibility.Attribute]? = nil, excluding: Set<NSAccessibility.Attribute> = []
    ) -> (metadata: ElementMetadata, truncated: Bool) {
        let role = batch.snapshotRole
        func requested(_ detail: ElementSnapshotRequest.Detail) -> Bool { request.details.contains(detail) && (role.map { request.rolesByDetail[detail]?.contains($0) ?? true } ?? true) }
        func read<Value>(_ include: Bool, _ operation: () throws(AccessibilityError) -> Value) -> Result<Value, AccessibilityError>? { include ? Result(catching: operation) : nil }
        func page<Value>(_ result: Result<[Value], AccessibilityError>?) -> Result<[Value], AccessibilityError>? { result?.map { Array($0.prefix(limit)) } }
        func readings<Key: Hashable, Value>(_ names: some Sequence<Key>, _ read: (Key) throws(AccessibilityError) -> Value) -> [Key: Result<Value, AccessibilityError>] {
            Dictionary(uniqueKeysWithValues: names.map { name in (name, Result { () throws(AccessibilityError) in try read(name) }) })
        }
        let attributes = read(requested(.attributeNames)) { () throws(AccessibilityError) in
            let available =
                switch advertised {
                case let names?: names
                case nil: try attributeNames()
                }
            return OrderedSet(available).subtracting(excluding).sorted { left, right in left.rawValue < right.rawValue }
        }
        let parameters = read(requested(.parameterizedAttributes)) { () throws(AccessibilityError) in try parameterizedAttributes().sorted { left, right in left.rawValue < right.rawValue } }
        let descriptions = requested(.actionDescriptions)
        let offered = read(descriptions || requested(.actions)) { () throws(AccessibilityError) in try OrderedSet(actions()).elements }
        let names = page(offered)
        let lengths = [attributes?.success?.count, parameters?.success?.count, offered?.success?.count]
        let described = descriptions ? names?.success?.filter { !request.excludingActionDescriptions.contains($0) } : nil
        let counts = readings(OrderedSet(request.counting), attributeCount)
        let writable = OrderedSet(request.checkingSettable).union(requested(.settableValue) ? [.value] : [])
        let collection: NSAccessibility.Attribute = role?.rowAttribute ?? .rows
        let reported = collection == .rows ? batch[.rowCount]?.observation.projected?.index : nil
        let metadata = ElementMetadata(
            actions: names, descriptions: described.map { readings($0, description(of:)) }, attributeNames: page(attributes), parameterizedAttributeNames: page(parameters),
            window: read(requested(.window)) { () throws(AccessibilityError) in try drawingWindow() }, writability: readings(writable, isSettable), counts: counts,
            rowCount: requested(.rowCount) ? reported.map(Result.success) ?? counts[collection] ?? Result { () throws(AccessibilityError) in try attributeCount(collection) } : nil)
        return (metadata, lengths.contains { ($0 ?? 0) > limit })
    }

    // --- [PAGES]

    package static func isCollection(_ name: NSAccessibility.Attribute) -> Bool { Element.Names.arrayAttributes.contains(name) }

    package func observedField(_ name: NSAccessibility.Attribute, offset: Int, limit: Int?, decoding: AttributeDecoding) -> ElementSnapshot<AXElementHandle>.Field {
        let count = limit.map { _ in Result { () throws(AccessibilityError) in try attributeCount(name) } }
        let (total, countError) = (count?.success, count?.failure)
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
