package import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
@unsafe @preconcurrency internal import CoreFoundation
internal import Encoding
internal import OrderedCollections
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class AttributeRecovery: Sendable {
    private let remaining = Mutex<[NSAccessibility.Attribute: Int?]>([:])
    private let limit: Int?
    fileprivate let protecting: Bool

    init?(retryingOmissions: Bool, protecting: Bool = false, limit: Int? = nil) {
        switch (retryingOmissions, protecting) {
        case (false, false): return nil
        case (_, let protecting): (self.protecting, self.limit) = (protecting, retryingOmissions ? limit.map { max(0, $0) } : 0)
        }
    }

    fileprivate func hasAttempts(for name: NSAccessibility.Attribute) -> Bool { limit == nil || limit != 0 && remaining.withLock { $0[name, default: limit] != 0 } }

    fileprivate func recover(
        _ field: ElementSnapshot<AXElementHandle>.Field, by retry: (ElementSnapshot<AXElementHandle>.Field) throws(AccessibilityError) -> ElementSnapshot<AXElementHandle>.Field
    ) throws(AccessibilityError) -> ElementSnapshot<AXElementHandle>.Field? {
        let attempts = limit.flatMap { limit in
            remaining.withLock { held in
                let available = held[field.name, default: limit]
                held.updateValue(available.map { max(0, $0 - 1) }, forKey: field.name)
                return available
            }
        }
        let reply = attempts == 0 ? nil : try retry(field)
        switch (attempts, reply) {
        case (.some, let read?) where read.error == nil && !read.truncated && read.observation.projected?.isComplete == true: remaining.withLock { $0[field.name, default: limit] = nil }
        default: break
        }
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
        advertised: [NSAccessibility.Attribute]? = nil
    ) -> Attributes {
        var unique = OrderedSet<NSAccessibility.Attribute>(minimumCapacity: requested.count)
        let positions = requested.map { unique.append($0).index }
        let names = unique.elements

        func copy(_ keys: [NSAccessibility.Attribute]) -> (answer: AXError, fields: [ElementSnapshot<AXElementHandle>.Field], failure: AccessibilityError?) {
            do throws(AccessibilityError) {
                let (status, values) = try readOutcome(CFArray?.none) { output in ProcessRequests.copyAttributes(of: self, keys as CFArray, into: &output) }
                let reply = Attributes.decode(status, names: keys, entries: status == .success ? values?.objects : nil, decoding: decoding)
                switch status {
                case .success where reply.fields.contains(where: { $0.observation == .unanswered }): ProcessRequests.replied(.cannotComplete)
                default: break
                }
                return reply
            } catch { return (.failure, keys.map { .init(name: $0, observation: .refused(.failure)) }, error) }
        }
        func attempt<Value>(_ read: () throws(AccessibilityError) -> Value) throws(AccessibilityError) -> Result<Value, AccessibilityError> {
            do throws(AccessibilityError) { return .success(try read()) } catch where ![.cancelled, .noSuchProcess, .notOpen].contains(error.cause) { return .failure(error) }
        }
        func discover(reusing prior: Result<Set<NSAccessibility.Attribute>, AccessibilityError>? = nil) throws(AccessibilityError) -> Result<Set<NSAccessibility.Attribute>, AccessibilityError> {
            switch (prior, advertised) {
            case (let result?, _): result
            case (nil, let names?): .success(Set(names))
            case (nil, nil): try attempt { () throws(AccessibilityError) in try Set(attributeNames()) }
            }
        }

        let (answer, sampled, failure) = names.isEmpty ? (AXError.success, [], nil) : copy(names)
        var fields = sampled
        var supplemented = false
        var recovered = false
        func recover() throws(AccessibilityError) {
            let discovery: Result<Set<NSAccessibility.Attribute>, AccessibilityError>?
            switch answer {
            case .failure, .attributeUnsupported, .illegalArgument, .notImplemented: discovery = try discover()
            case .success where recovery != nil || !required.isEmpty: discovery = nil
            default: return
            }
            let included = discovery?.success.map { names.filter($0.contains) } ?? []
            switch discovery {
            case .failure(let error)?:
                fields = fields.map { $0.failing(with: error) }
                supplemented = true
            case .success(let offered)? where !included.isEmpty && included.count < names.count:
                let narrowed = try attempt { () throws(AccessibilityError) in
                    let reply = copy(included)
                    try reply.failure?.raise()
                    try reply.answer.check()
                    return reply.fields
                }
                supplemented = true
                switch narrowed {
                case .success(let replies):
                    var slots = replies.makeIterator()
                    fields = fields.map { offered.contains($0.name) ? slots.next() ?? $0 : $0 }
                    recovered = true
                case .failure(let error): fields = fields.map { offered.contains($0.name) ? $0.failing(with: error) : $0 }
                }
            default: break
            }

            let refused = answer != .success && !recovered
            func omitted(_ field: ElementSnapshot<AXElementHandle>.Field) -> Bool { refused || discovery?.success?.contains(field.name) == false || field.observation.isOmitted }
            func retry(_ field: ElementSnapshot<AXElementHandle>.Field) throws(AccessibilityError) -> ElementSnapshot<AXElementHandle>.Field {
                supplemented = true
                let reply = try attempt { () throws(AccessibilityError) in
                    let read = try observeField(field.name, decoding: decoding)
                    _ = try read.observation.value()
                    return read
                }
                switch reply {
                case .success(let read):
                    recovered = true
                    return read
                case .failure(let error): return field.failing(with: error)
                }
            }
            func demand(_ keys: Set<NSAccessibility.Attribute>) throws(AccessibilityError) {
                fields = keys.isEmpty ? fields : try fields.map { field throws(AccessibilityError) in keys.contains(field.name) && omitted(field) ? try retry(field) : field }
            }
            let probes = recovery?.protecting == true ? required.intersection(contentProtectionAttributes) : []
            try demand(probes)
            switch recovery {
            case let recovery? where recovery.protecting && ElementSnapshot.protection(in: fields) != .success(false): return
            default: break
            }
            try demand(required.subtracting(probes))
            func optional(_ field: ElementSnapshot<AXElementHandle>.Field) -> Bool { !required.contains(field.name) && omitted(field) && recovery?.hasAttempts(for: field.name) == true }
            switch recovery {
            case let recovery? where fields.contains(where: optional):
                let available = try discover(reusing: discovery)
                fields = try fields.map { field throws(AccessibilityError) in
                    switch available {
                    case .success(let offered) where offered.contains(field.name) && optional(field): try recovery.recover(field, by: retry) ?? field
                    case .failure(let error) where optional(field): field.failing(with: error)
                    default: field
                    }
                }
                supplemented = supplemented || available.failure != nil
            default: break
            }
        }

        let error = failure ?? AccessibilityError.failure(of: recover)
        let ordered = names.count == positions.count ? fields : positions.map { fields[$0] }
        return Attributes(answer: answer, fields: ordered, failure: error, isSupplemented: supplemented, isRecovered: recovered)
    }
}
