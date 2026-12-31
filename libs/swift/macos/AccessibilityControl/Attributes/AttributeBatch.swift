internal import Algorithms
package import AppKit
@unsafe @preconcurrency package import ApplicationServices.HIServices
internal import CasePathsCore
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

    fileprivate func hasAttempts(for name: NSAccessibility.Attribute) -> Bool { remaining.withLock { $0[name, default: limit] != 0 } }

    fileprivate func recover(
        _ field: ElementSnapshot<AXElementHandle>.Field, by retry: (ElementSnapshot<AXElementHandle>.Field) throws(AccessibilityError) -> ElementSnapshot<AXElementHandle>.Field
    ) throws(AccessibilityError) -> ElementSnapshot<AXElementHandle>.Field? {
        let attempts = remaining.withLock { held in
            let available = held[field.name, default: limit]
            held.updateValue(available.map { max(0, $0 - 1) }, forKey: field.name)
            return available
        }
        switch attempts {
        case 0?: return nil
        default:
            let reply = try retry(field)
            let isRecovered = reply.error == nil && reply.observation[case: \.value]?.isComplete == true
            remaining.withLock { held in _ = isRecovered ? held.updateValue(nil, forKey: field.name) : nil }
            return reply
        }
    }
}

extension AXUIElement {
    package struct Attributes: Sendable {
        package let answer: AXError
        package let fields: [ElementSnapshot<AXElementHandle>.Field]
        let isSupplemented: Bool
        fileprivate let failure: AccessibilityError?
        fileprivate let isRecovered: Bool
        private let positions: [NSAccessibility.Attribute: Int]

        init(answer: AXError, fields: [ElementSnapshot<AXElementHandle>.Field], failure: AccessibilityError? = nil, isRecovered: Bool = false, isSupplemented: Bool = false) {
            (self.answer, self.fields, self.failure, self.isRecovered, self.isSupplemented) = (answer, fields, failure, isRecovered, isSupplemented)
            positions = Dictionary(fields.enumerated().map { index, field in (field.name, index) }) { first, _ in first }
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

        package func error(for attribute: NSAccessibility.Attribute) -> AccessibilityError? { self[attribute]?.error ?? Result(catching: answered)[case: \.failure] }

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
        let names = OrderedSet(requested).elements
        do throws(AccessibilityError) {
            let batch = names.isEmpty ? Attributes(answer: .success, fields: []) : try recovered(names, by: recovery, requiring: required, decoding: decoding, advertised: advertised)
            return names.count == requested.count
                ? batch : Attributes(answer: batch.answer, fields: requested.compactMap { batch[$0] }, failure: batch.failure, isRecovered: batch.isRecovered, isSupplemented: batch.isSupplemented)
        } catch { return Attributes(unread: requested, failure: error) }
    }

    private func recovered(
        _ names: [NSAccessibility.Attribute], by recovery: AttributeRecovery?, requiring required: Set<NSAccessibility.Attribute>, decoding: AttributeDecoding, advertised: [NSAccessibility.Attribute]?
    ) throws(AccessibilityError) -> Attributes {
        func supplement<Value>(_ read: () throws(AccessibilityError) -> Value) throws(AccessibilityError) -> Result<Value, AccessibilityError> {
            do throws(AccessibilityError) { return .success(try read()) } catch where ![.cancelled, .noSuchProcess, .notOpen].contains(error.cause) { return .failure(error) }
        }
        func discover() throws(AccessibilityError) -> Result<Set<NSAccessibility.Attribute>, AccessibilityError> {
            switch advertised {
            case let names?: .success(Set(names))
            case nil: try supplement { () throws(AccessibilityError) in try Set(attributeNames()) }
            }
        }

        let initial = try copyAttributes(names, decoding: decoding)
        let isRefused = [.failure, .attributeUnsupported, .illegalArgument, .notImplemented].contains(initial.answer)
        let discovery = isRefused ? try discover() : nil
        let offered = discovery?[case: \.success].map { available in names.filter(available.contains) } ?? []
        let isNarrower = !offered.isEmpty && offered.count < names.count
        let narrowing = isNarrower ? try supplement { () throws(AccessibilityError) in try copyAttributes(offered, decoding: decoding).answered() } : nil
        let received = narrowing?[case: \.success] ?? initial
        let base =
            discovery == nil
            ? initial.fields
            : initial.fields.map { field in
                let failure = discovery?[case: \.failure] ?? (discovery?[case: \.success]?.contains(field.name) == true ? narrowing?[case: \.failure] : nil)
                return failure.map { field.failing(with: $0) } ?? received[field.name] ?? field
            }
        func assembled(_ replies: [ElementSnapshot<AXElementHandle>.Field]) -> Attributes {
            let latest = replies.keyed(by: \.name)
            return Attributes(
                answer: received.answer, fields: base.map { latest[$0.name] ?? $0 }, failure: received.failure, isRecovered: replies.contains { $0.error == nil },
                isSupplemented: isNarrower || !replies.isEmpty)
        }
        func retry(_ field: ElementSnapshot<AXElementHandle>.Field) throws(AccessibilityError) -> ElementSnapshot<AXElementHandle>.Field {
            let reply = try supplement { () throws(AccessibilityError) -> ElementSnapshot<AXElementHandle>.Field in
                let read = try observeField(field.name, decoding: decoding)
                _ = try read.observation.value()
                return read
            }
            return switch reply {
            case .success(let read): read
            case .failure(let error): field.failing(with: error)
            }
        }

        let isPartial = received.failure == nil && (received.answer == .success || discovery != nil)
        let omissions = isPartial ? base.filter { received.answer != .success || received[$0.name]?.observation.isOmitted ?? true } : []
        switch discovery {
        case nil where omissions.isEmpty: return initial
        default: break
        }
        let (optional, demanded) = omissions.partitioned { required.contains($0.name) }
        let (details, probes) = demanded.partitioned { recovery?.protecting == true && contentProtectionAttributes.contains($0.name) }
        let retried = optional.filter { recovery?.hasAttempts(for: $0.name) == true }
        let evidence = try probes.map(retry)
        let hasFurtherWork = !details.isEmpty || !retried.isEmpty
        let isWithheld = recovery?.protecting == true && hasFurtherWork && Result(catching: assembled(evidence).isProtected) != .success(false)
        let answers = isWithheld ? [] : try details.map(retry)
        let available: Result<Set<NSAccessibility.Attribute>, AccessibilityError>? =
            switch (isWithheld || retried.isEmpty, discovery) {
            case (true, _): nil
            case (false, let known?): known
            case (false, nil): try discover()
            }
        let supplemental = try retried.map { field throws(AccessibilityError) -> ElementSnapshot<AXElementHandle>.Field? in
            switch available {
            case .success(let names)? where names.contains(field.name): try recovery?.recover(field, by: retry)
            case .failure(let error)?: field.failing(with: error)
            default: nil
            }
        }
        return assembled(evidence + answers + supplemental.compactMap(\.self))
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
