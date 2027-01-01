internal import Algorithms
package import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
@unsafe @preconcurrency internal import CoreFoundation
internal import Encoding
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

    fileprivate func hasAttempts(for name: NSAccessibility.Attribute) -> Bool { limit == nil || remaining.withLock { $0[name, default: limit] != 0 } }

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
        switch attempts {
        case 0?: return nil
        case nil: return try retry(field)
        case .some:
            let reply = try retry(field)
            switch reply.observation {
            case .value(let value) where reply.error == nil && value.isComplete: remaining.withLock { $0[field.name, default: limit] = nil }
            default: break
            }
            return reply
        }
    }
}

extension AXUIElement {
    package struct Attributes: Sendable {
        package let answer: AXError
        package private(set) var fields: [ElementSnapshot<AXElementHandle>.Field]
        private(set) var isSupplemented: Bool
        fileprivate let failure: AccessibilityError?
        private var isRecovered = false
        private let positions: [NSAccessibility.Attribute: Int]

        init(answer: AXError, fields: [ElementSnapshot<AXElementHandle>.Field], failure: AccessibilityError? = nil, isSupplemented: Bool = false) {
            (self.answer, self.fields, self.failure, self.isSupplemented) = (answer, fields, failure, isSupplemented)
            positions = Dictionary(fields.enumerated().lazy.map { index, field in (field.name, index) }) { first, _ in first }
        }

        init(answer: AXError, names: [NSAccessibility.Attribute], entries: (any RandomAccessCollection<AnyObject?>)?, decoding: AttributeDecoding = .init()) {
            let failure: AccessibilityError? =
                switch (answer, entries?.count) {
                case (.success, nil) where !names.isEmpty: .missing
                case (.success, let count?) where count > names.count: .malformed
                default: nil
                }
            let slots = entries.map { AnySequence<AnyObject?>($0).makeIterator() }
            let fields = names.map { name in
                failure == .malformed
                    ? ElementSnapshot<AXElementHandle>.Field(name: name, observation: .malformed)
                    : ElementSnapshot<AXElementHandle>.Field(name, answer: answer, raw: slots?.next() ?? nil, decoding: decoding)
            }
            self.init(answer: answer, fields: fields, failure: failure)
        }

        fileprivate init(unread names: [NSAccessibility.Attribute], failure: AccessibilityError) {
            self.init(answer: .failure, fields: names.map { .init(name: $0, observation: .refused(.failure)) }, failure: failure)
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

        fileprivate mutating func supplement(
            _ slots: [Int], by read: (ElementSnapshot<AXElementHandle>.Field) throws(AccessibilityError) -> ElementSnapshot<AXElementHandle>.Field?
        ) throws(AccessibilityError) {
            try slots.forEach { slot throws(AccessibilityError) in
                switch try read(fields[slot]) {
                case nil: break
                case let reply?:
                    fields[slot] = reply
                    isSupplemented = true
                    isRecovered = isRecovered || reply.error == nil
                }
            }
        }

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
        do throws(AccessibilityError) {
            return requested.isEmpty ? Attributes(answer: .success, fields: []) : try recovered(requested, by: recovery, requiring: required, decoding: decoding, advertised: advertised)
        } catch { return Attributes(unread: requested, failure: error) }
    }

    private func recovered(
        _ names: [NSAccessibility.Attribute], by recovery: AttributeRecovery?, requiring required: Set<NSAccessibility.Attribute>, decoding: AttributeDecoding, advertised: [NSAccessibility.Attribute]?
    ) throws(AccessibilityError) -> Attributes {
        func attempt<Value>(_ read: () throws(AccessibilityError) -> Value) throws(AccessibilityError) -> Result<Value, AccessibilityError> {
            do throws(AccessibilityError) { return .success(try read()) } catch where ![.cancelled, .noSuchProcess, .notOpen].contains(error.cause) { return .failure(error) }
        }
        func discover() throws(AccessibilityError) -> Result<Set<NSAccessibility.Attribute>, AccessibilityError> {
            switch advertised {
            case let names?: .success(Set(names))
            case nil: try attempt { () throws(AccessibilityError) in try Set(attributeNames()) }
            }
        }

        let initial = try copyAttributes(names, decoding: decoding)
        let discovery: Result<Set<NSAccessibility.Attribute>, AccessibilityError>?
        switch initial.answer {
        case .failure, .attributeUnsupported, .illegalArgument, .notImplemented: discovery = try discover()
        case .success where initial.failure == nil && (recovery != nil || !required.isEmpty) && initial.fields.contains(where: { $0.observation.isOmitted }): discovery = nil
        default: return initial
        }
        let offered = discovery?.success.map { names.filter($0.contains) } ?? []
        let isNarrower = !offered.isEmpty && offered.count < names.count
        let narrowing = isNarrower ? try attempt { () throws(AccessibilityError) in try copyAttributes(offered, decoding: decoding).answered() } : nil
        var slots = narrowing?.success?.fields.makeIterator()
        let base =
            discovery == nil
            ? initial.fields
            : initial.fields.map { field in
                switch discovery {
                case .failure(let error)?: field.failing(with: error)
                case .success(let names)? where names.contains(field.name): narrowing?.failure.map { field.failing(with: $0) } ?? slots?.next() ?? field
                default: field
                }
            }
        func retry(_ field: ElementSnapshot<AXElementHandle>.Field) throws(AccessibilityError) -> ElementSnapshot<AXElementHandle>.Field {
            let reply = try attempt { () throws(AccessibilityError) -> ElementSnapshot<AXElementHandle>.Field in
                let read = try observeField(field.name, decoding: decoding)
                _ = try read.observation.value()
                return read
            }
            return switch reply {
            case .success(let read): read
            case .failure(let error): field.failing(with: error)
            }
        }

        var batch = discovery == nil ? initial : Attributes(answer: narrowing?.success?.answer ?? initial.answer, fields: base, isSupplemented: isNarrower)
        let omissions = base.indices.filter { batch.answer != .success || isNarrower && discovery?.success?.contains(names[$0]) == false || base[$0].observation.isOmitted }
        let (optional, demanded) = omissions.partitioned { required.contains(names[$0]) }
        let (details, probes) = demanded.partitioned { recovery?.protecting == true && contentProtectionAttributes.contains(names[$0]) }
        let retried = optional.filter { recovery?.hasAttempts(for: names[$0]) == true }
        try batch.supplement(probes, by: retry)
        switch recovery {
        case let recovery? where recovery.protecting && (!details.isEmpty || !retried.isEmpty) && Result(catching: batch.isProtected) != .success(false): return batch
        default: break
        }
        try batch.supplement(details, by: retry)
        let available = retried.isEmpty || discovery != nil ? discovery : try discover()
        try batch.supplement(retried) { field throws(AccessibilityError) in
            switch available {
            case .success(let names)? where names.contains(field.name): try recovery?.recover(field, by: retry)
            case .failure(let error)?: field.failing(with: error)
            default: nil
            }
        }
        return batch
    }

    private func copyAttributes(_ names: [NSAccessibility.Attribute], decoding: AttributeDecoding) throws(AccessibilityError) -> Attributes {
        let keys = names.map(\.rawValue) as CFArray
        let (status, values) = try readOutcome(CFArray?.none) { output in ProcessRequests.copyAttributes(of: self, keys, into: &output) }
        let reply = Attributes(answer: status, names: names, entries: values?.objects, decoding: decoding)
        switch status {
        case .success where reply.fields.contains(where: { $0.observation == .unanswered }): ProcessRequests.replied(.cannotComplete)
        default: break
        }
        return reply
    }
}
