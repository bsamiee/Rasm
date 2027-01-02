package import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
@unsafe @preconcurrency internal import CoreFoundation
internal import Encoding
internal import OrderedCollections
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class AttributeRecovery: Sendable {
    private let remaining = Mutex<[NSAccessibility.Attribute: Int]>([:])
    private let limit: Int?
    fileprivate let protecting: Bool

    init?(retryingOmissions: Bool, protecting: Bool = false, limit: Int? = nil) {
        switch (retryingOmissions, protecting) {
        case (false, false): return nil
        case (_, let protecting): (self.protecting, self.limit) = (protecting, retryingOmissions ? limit.map { max(0, $0) } : 0)
        }
    }

    fileprivate func hasAttempts(for name: NSAccessibility.Attribute) -> Bool { remaining.withLock { $0[name] ?? limit ?? .max } > 0 }

    fileprivate func recover(
        _ field: ElementSnapshot<AXElementHandle>.Field, by retry: (ElementSnapshot<AXElementHandle>.Field) throws(AccessibilityError) -> ElementSnapshot<AXElementHandle>.Field
    ) throws(AccessibilityError) -> ElementSnapshot<AXElementHandle>.Field? {
        let admitted = remaining.withLock { held in
            let available = held[field.name] ?? limit ?? .max
            held[field.name] = max(0, available - 1)
            return available > 0
        }
        let reply = admitted ? try retry(field) : nil
        let complete = reply?.error == nil && reply?.truncated == false && reply?.observation.projected?.isComplete == true
        remaining.withLock { $0[field.name] = complete ? .max : $0[field.name] }
        return reply
    }
}

extension AXUIElement {
    package struct Attributes: Sendable {
        package let answer: AXError
        package let fields: [ElementSnapshot<AXElementHandle>.Field]
        let isSupplemented: Bool
        private let isRecovered: Bool
        private let failure: AccessibilityError?
        private let positions: [NSAccessibility.Attribute: Int]

        init(answer: AXError, fields: [ElementSnapshot<AXElementHandle>.Field], failure: AccessibilityError? = nil, isSupplemented: Bool = false, isRecovered: Bool = false) {
            (self.answer, self.fields, self.failure, self.isSupplemented, self.isRecovered) = (answer, fields, failure, isSupplemented, isRecovered)
            positions = Dictionary(fields.enumerated().lazy.map { index, field in (field.name, index) }) { first, _ in first }
        }

        init(answer: AXError, names: [NSAccessibility.Attribute], entries: (any RandomAccessCollection<AnyObject?>)?, decoding: AttributeDecoding = .init()) {
            let reply = Self.decode(answer, names: names, entries: entries, decoding: decoding)
            self.init(answer: answer, fields: reply.fields, failure: reply.failure)
        }

        fileprivate static func decode(
            _ answer: AXError, names: [NSAccessibility.Attribute], entries: (any RandomAccessCollection<AnyObject?>)?, decoding: AttributeDecoding
        ) -> (answer: AXError, fields: [ElementSnapshot<AXElementHandle>.Field], failure: AccessibilityError?) {
            func fields(_ replies: some RandomAccessCollection<AnyObject?>) -> [ElementSnapshot<AXElementHandle>.Field] {
                var slots = replies.makeIterator()
                return names.map { .init($0, answer: answer, raw: slots.next() ?? nil, decoding: decoding) }
            }
            switch (answer, entries) {
            case (.success, let replies?) where replies.count > names.count:
                decoding.beginField()
                return (answer, names.map { .init(name: $0, observation: .malformed) }, .malformed)
            case (.success, let replies?): return (answer, fields(replies), nil)
            default: return (answer, names.map { .init($0, answer: answer, raw: nil, decoding: decoding) }, answer == .success && !names.isEmpty ? .missing : nil)
            }
        }

        // --- [NAMES]

        package var values: [NSAccessibility.Attribute: AttributeValue<AXElementHandle>] { positions.compactMapValues { fields[$0].observation.projected } }

        package subscript(_ name: NSAccessibility.Attribute) -> ElementSnapshot<AXElementHandle>.Field? { positions[name].map { fields[$0] } }

        package func value(_ attribute: NSAccessibility.Attribute) throws(AccessibilityError) -> AttributeValue<AXElementHandle>? {
            let field = try answered()[attribute].required(or: .missing)
            try field.error?.raise()
            return try field.observation.value()
        }

        package func error(for attribute: NSAccessibility.Attribute) -> AccessibilityError? { self[attribute]?.error ?? Result(catching: answered).failure }

        package func element(_ attribute: NSAccessibility.Attribute) throws(AccessibilityError) -> AXUIElement? {
            try value(attribute).map { value throws(AccessibilityError) in try value.reference.get().element }
        }

        package func elements(_ attribute: NSAccessibility.Attribute) throws(AccessibilityError) -> [AXUIElement] { try value(attribute)?.requiredElements() ?? [] }

        // --- [OUTCOME]

        package func answered() throws(AccessibilityError) -> Self {
            try failure?.raise()
            try AccessibilityError.require(answer == .success || isRecovered, answer.responseError())
            return self
        }

        package func isProtected() throws(AccessibilityError) -> Bool { try (ElementSnapshot.protection(in: answered().fields) ?? .failure(.missing)).get() }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AXUIElement {
    package func attributes(_ requested: [NSAccessibility.Attribute], required: Set<NSAccessibility.Attribute> = [], decoding: AttributeDecoding = .init()) -> Attributes {
        attributes(requested, recovery: nil, required: required, decoding: decoding)
    }

    func attributes(
        _ requested: [NSAccessibility.Attribute], recovery: AttributeRecovery?, required: Set<NSAccessibility.Attribute>, decoding: AttributeDecoding = .init(),
        advertised: [NSAccessibility.Attribute]? = nil, options: AXCopyMultipleAttributeOptions = []
    ) -> Attributes {
        var unique = OrderedSet<NSAccessibility.Attribute>(minimumCapacity: requested.count)
        let positions = requested.map { unique.append($0).index }
        let names = unique.elements

        func copy(_ keys: [NSAccessibility.Attribute]) -> (answer: AXError, fields: [ElementSnapshot<AXElementHandle>.Field], failure: AccessibilityError?) {
            do throws(AccessibilityError) {
                let (status, values) = try readOutcome(CFArray?.none) { output in ProcessRequests.copyAttributes(of: self, keys as CFArray, options: options, into: &output) }
                let reply = Attributes.decode(status, names: keys, entries: status == .success ? values?.objects : nil, decoding: decoding)
                let response: AXError = reply.fields.contains { $0.observation == .unanswered } ? .cannotComplete : status
                ProcessRequests.replied(response)
                return reply
            } catch { return (.failure, keys.map { .init(name: $0, observation: .refused(.failure)) }, error) }
        }
        func attempt<Value>(_ read: () throws(AccessibilityError) -> Value) throws(AccessibilityError) -> Result<Value, AccessibilityError> {
            do throws(AccessibilityError) { return .success(try read()) } catch where ![.cancelled, .noSuchProcess, .notOpen].contains(error) { return .failure(error) }
        }
        func discover(reusing prior: Result<Set<NSAccessibility.Attribute>, AccessibilityError>? = nil) throws(AccessibilityError) -> Result<Set<NSAccessibility.Attribute>, AccessibilityError> {
            switch (prior, advertised) {
            case (let result?, _): result
            case (nil, let names?): .success(Set(names))
            case (nil, nil): try attempt { () throws(AccessibilityError) in try Set(attributeNames()) }
            }
        }

        let (answer, sampled, failure) = names.isEmpty ? (AXError.success, [], nil) : copy(names)
        let isRejected = [.failure, .attributeUnsupported, .illegalArgument, .notImplemented].contains(answer)
        var fields = sampled
        var (supplemented, recovered) = (false, false)
        func recover() throws(AccessibilityError) {
            let discovery = try isRejected ? discover() : nil
            let included = discovery?.success.map { names.filter($0.contains) } ?? []
            let narrowed =
                included.isEmpty || included.count == names.count
                ? nil
                : try attempt { () throws(AccessibilityError) in
                    let reply = copy(included)
                    try reply.failure?.raise()
                    try reply.answer.check()
                    return Dictionary(uniqueKeysWithValues: reply.fields.map { ($0.name, $0) })
                }
            (supplemented, recovered) = (discovery?.failure != nil || narrowed != nil, narrowed?.success != nil)
            fields = sampled.map { field in
                let error = discovery?.failure ?? (included.contains(field.name) ? narrowed?.failure : nil)
                return error.map { field.failing(with: $0) } ?? narrowed?.success?[field.name] ?? field
            }

            let isRefused = answer != .success && !recovered
            func isOmitted(_ field: ElementSnapshot<AXElementHandle>.Field) -> Bool { isRefused || discovery?.success?.contains(field.name) == false || field.observation.isOmitted }
            func retry(_ field: ElementSnapshot<AXElementHandle>.Field) throws(AccessibilityError) -> ElementSnapshot<AXElementHandle>.Field {
                let reply = try attempt { () throws(AccessibilityError) in
                    let read = try observeField(field.name, decoding: decoding)
                    _ = try read.observation.value()
                    return read
                }
                (supplemented, recovered) = (true, recovered || reply.success != nil)
                return switch reply {
                case .success(let read): read
                case .failure(let error): field.failing(with: error)
                }
            }
            func refill(_ keys: Set<NSAccessibility.Attribute>, offering offered: Result<Set<NSAccessibility.Attribute>, AccessibilityError>? = nil) throws(AccessibilityError) {
                fields = try fields.map { field throws(AccessibilityError) in
                    switch (keys.contains(field.name) && isOmitted(field), offered) {
                    case (true, nil): try retry(field)
                    case (true, .success(let names)?) where names.contains(field.name): try recovery?.recover(field, by: retry) ?? field
                    case (true, .failure(let error)?): field.failing(with: error)
                    case (true, .success?), (false, _): field
                    }
                }
            }
            let isProtecting = recovery?.protecting == true
            let probes = isProtecting ? required.intersection(contentProtectionAttributes) : []
            try refill(probes)
            let isDisclosed = !isProtecting || ElementSnapshot.protection(in: fields) == .success(false)
            try refill(isDisclosed ? required.subtracting(probes) : [])
            let optional = Set(fields.lazy.filter { isDisclosed && !required.contains($0.name) && isOmitted($0) && recovery?.hasAttempts(for: $0.name) == true }.map(\.name))
            let available = try optional.isEmpty ? nil : discover(reusing: discovery)
            try refill(optional, offering: available)
            supplemented = supplemented || available?.failure != nil
        }

        let canRecover = !options.contains(.stopOnError) && (isRejected || answer == .success && (recovery != nil || !required.isEmpty))
        let error = failure ?? (canRecover ? AccessibilityError.failure(of: recover) : nil)
        let ordered = names.count == positions.count ? fields : positions.map { fields[$0] }
        return Attributes(answer: answer, fields: ordered, failure: error, isSupplemented: supplemented, isRecovered: recovered)
    }
}
