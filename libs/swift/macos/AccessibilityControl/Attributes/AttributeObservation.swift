package import AppKit
@unsafe @preconcurrency public import ApplicationServices.HIServices
internal import CasePathsCore
@unsafe @preconcurrency internal import CoreFoundation
internal import Encoding
internal import Foundation
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

package final class AttributeDecoding {
    static let defaultDepthLimit = 128
    package let arrayLimit: Int
    private let depthLimit: Int
    private let itemLimit: Int
    private var remaining: Int
    package private(set) var counts: [NSAccessibility.Attribute: Int] = [:]
    package private(set) var truncated = false

    package init(arrayLimit: Int, depthLimit: Int? = nil, itemLimit: Int? = nil) {
        let items = max(0, itemLimit ?? 16_384)
        (self.arrayLimit, self.depthLimit, self.itemLimit, remaining) = (max(0, arrayLimit), max(0, depthLimit ?? Self.defaultDepthLimit), items, items)
    }

    func begin(_ name: NSAccessibility.Attribute?, value: CFTypeRef) {
        remaining = itemLimit
        switch (name, CFGetTypeID(value)) {
        case (let name?, CFArrayGetTypeID()): counts[name] = CFArrayGetCount(unsafe unsafeDowncast(value, to: CFArray.self))
        default: break
        }
    }

    func admitsContainer(at depth: Int) -> Bool {
        let admitted = depth <= depthLimit
        truncated = truncated || !admitted
        return admitted
    }

    func take(_ count: Int, upTo limit: Int = .max, minimum: Int = 0) -> Int {
        let admitted =
            switch min(remaining, limit, count) {
            case ..<minimum: 0
            case let available: available
            }
        remaining -= admitted
        truncated = truncated || admitted < count
        return admitted
    }
}

public enum AttributeObservation<Reference: Hashable & Sendable>: Hashable, Sendable {
    case value(AttributeValue<Reference>)
    case refused(AXError)
    case unanswered
    case null
    case missing
    case malformed

    // --- [PROJECTIONS]

    package var projected: AttributeValue<Reference>? {
        switch self {
        case .value(let value): value
        case .refused(let status) where !status.isAbsent: .refused(error: .known(status))
        default: nil
        }
    }

    package func value(process: pid_t?) throws(AccessibilityError) -> AttributeValue<Reference>? {
        switch self {
        case .null, .refused(.noValue), .refused(.attributeUnsupported): nil
        default: try requiredValue(process: process)
        }
    }

    package func requiredValue(process: pid_t?) throws(AccessibilityError) -> AttributeValue<Reference> {
        switch self {
        case .value(let value): value
        case .refused(let status): throw AccessibilityError(status, process: process)
        case .unanswered: throw AccessibilityError(.cannotComplete, process: process)
        case .null: throw .null
        case .missing: throw .missing
        case .malformed: throw .malformed
        }
    }

    // --- [REFERENCES]

    public func map<Other: Hashable & Sendable, Failure: Error>(_ transform: (Reference) throws(Failure) -> Other) throws(Failure) -> AttributeObservation<Other> {
        try remapping { value throws(Failure) in try value.map(transform) }
    }

    public func compactMap<Other: Hashable & Sendable>(_ transform: (Reference) -> Other?) -> AttributeObservation<Other> { remapping { value in value.compactMap(transform) } }

    public func resolving<Other: Hashable & Sendable>(_ transform: (Reference) -> Other?) -> AttributeObservation<Other> { remapping { value in value.resolving(transform) } }

    private func remapping<Other: Hashable & Sendable, Failure: Error>(
        _ transform: (AttributeValue<Reference>) throws(Failure) -> AttributeValue<Other>?
    ) throws(Failure) -> AttributeObservation<Other> {
        switch self {
        case .value(let value): try transform(value).map(AttributeObservation<Other>.value) ?? .malformed
        case .refused(let status): .refused(status)
        case .unanswered: .unanswered
        case .null: .null
        case .missing: .missing
        case .malformed: .malformed
        }
    }
}

extension AttributeObservation<AXElementHandle> {
    init(answer: AXError, raw: CFTypeRef?, for name: NSAccessibility.Attribute? = nil, decoding: AttributeDecoding? = nil) {
        switch (answer, raw) {
        case (.success, let value?):
            decoding?.begin(name, value: value)
            self =
                switch AttributeValue<AXElementHandle>.decode(value, decoding: decoding) {
                case .null?: .null
                case .refused(.known(let status))?: Self(answer: status, raw: nil)
                case let decoded?: .value(decoded)
                case nil: .malformed
                }
        case (.success, nil): self = .missing
        case (.cannotComplete, _): self = .unanswered
        case (let status, _): self = .refused(status)
        }
    }

    var isOmitted: Bool {
        switch self {
        case .null, .missing, .refused(.noValue): true
        default: false
        }
    }
}

extension AXUIElement {
    package struct Attributes: Sendable {
        package let answer: AXError
        package let ordered: [(name: NSAccessibility.Attribute, observation: AttributeObservation<AXElementHandle>)]
        package let observations: [NSAccessibility.Attribute: AttributeObservation<AXElementHandle>]
        let slotErrors: [NSAccessibility.Attribute: AccessibilityError]
        private let process: pid_t?
        fileprivate let failure: AccessibilityError?
        private let recovered: Bool

        fileprivate init(
            answer: AXError, ordered: [(name: NSAccessibility.Attribute, observation: AttributeObservation<AXElementHandle>)], process: pid_t?, failure: AccessibilityError? = nil,
            recovered: Bool = false, slotErrors: [NSAccessibility.Attribute: AccessibilityError] = [:]
        ) {
            (self.answer, self.ordered, self.process, self.failure, self.recovered, self.slotErrors) = (answer, ordered, process, failure, recovered, slotErrors)
            observations = Dictionary(ordered) { first, _ in first }
        }

        package init(answer: AXError, observations: [NSAccessibility.Attribute: AttributeObservation<AXElementHandle>], process: pid_t?) {
            let ordered = observations.sorted { first, second in first.key.rawValue < second.key.rawValue }
            self.init(answer: answer, ordered: ordered.map { ($0.key, $0.value) }, process: process)
        }

        package init(answer: AXError, names: [NSAccessibility.Attribute], entries: (any RandomAccessCollection<AnyObject?>)?, process: pid_t?, decoding: AttributeDecoding? = nil) {
            let failure: AccessibilityError? =
                switch (answer, entries?.count) {
                case (.success, nil) where !names.isEmpty: .missing
                case (.success, let count?) where count > names.count: .malformed
                default: nil
                }
            let ordered = names.enumerated().map { index, name in
                let observation: AttributeObservation<AXElementHandle> =
                    switch entries {
                    case _ where failure == .malformed: .malformed
                    case let values? where answer == .success: AttributeObservation(answer: answer, raw: values.dropFirst(index).first.flatMap(\.self), for: name, decoding: decoding)
                    default: AttributeObservation(answer: answer, raw: nil)
                    }
                return (name, observation)
            }
            self.init(answer: answer, ordered: ordered, process: process, failure: failure)
        }

        package var values: [NSAccessibility.Attribute: AttributeValue<AXElementHandle>] { observations.compactMapValues(\.projected) }

        func retaining(_ fields: [(name: NSAccessibility.Attribute, observation: AttributeObservation<AXElementHandle>)]) -> Self {
            let names = Set(fields.map(\.name))
            return Self(answer: answer, ordered: fields, process: process, failure: failure, recovered: recovered, slotErrors: slotErrors.filter { names.contains($0.key) })
        }

        package func answered() throws(AccessibilityError) -> Self {
            switch failure {
            case let failure?: throw failure
            case nil where answer == .success || recovered: return self
            case nil: throw AccessibilityError(answer, process: process)
            }
        }

        package func value(_ attribute: NSAccessibility.Attribute) throws(AccessibilityError) -> AttributeValue<AXElementHandle>? {
            try observation(for: attribute).value(process: process)
        }

        package func error(for attribute: NSAccessibility.Attribute) -> AccessibilityError? { slotErrors[attribute] ?? Result(catching: answered)[case: \.failure] }

        func requiredValue(_ attribute: NSAccessibility.Attribute) throws(AccessibilityError) -> AttributeValue<AXElementHandle> {
            try observation(for: attribute).requiredValue(process: process)
        }

        private func observation(for attribute: NSAccessibility.Attribute) throws(AccessibilityError) -> AttributeObservation<AXElementHandle> {
            _ = try answered()
            switch slotErrors[attribute] {
            case let error?: throw error
            case nil: return try observations[attribute].required(or: .missing)
            }
        }

        package func isProtected() throws(AccessibilityError) -> Bool {
            _ = try answered()
            switch (observations[.subrole]?.projected?.text, observations[.containsProtectedContent]?.projected?.flag) {
            case (NSAccessibility.Subrole.secureTextField.rawValue?, _), (_, true?): return true
            default: break
            }
            func protection(_ attribute: NSAccessibility.Attribute) throws(AccessibilityError) -> AttributeValue<AXElementHandle>? {
                switch try observation(for: attribute) {
                case .refused(.noValue), .refused(.attributeUnsupported): nil
                case let observed: try observed.requiredValue(process: process)
                }
            }
            switch try protection(.subrole) {
            case .text("")?: throw .malformed
            case .text?, nil:
                return switch try protection(.containsProtectedContent) {
                case let value?: try value.flag.required()
                case nil: false
                }
            default: throw .malformed
            }
        }

        package func element(_ attribute: NSAccessibility.Attribute) throws(AccessibilityError) -> AXUIElement? {
            try value(attribute).map { value throws(AccessibilityError) in try value.requiredElement(process: process) }
        }

        package func elements(_ attribute: NSAccessibility.Attribute) throws(AccessibilityError) -> [AXUIElement] { try value(attribute)?.requiredElements(process: process) ?? [] }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AXUIElement {
    package func attributes(
        _ requested: [NSAccessibility.Attribute], retryingOmissions: Bool = false, required: Set<NSAccessibility.Attribute> = [], until deadline: ContinuousClock.Instant? = nil,
        decoding: AttributeDecoding? = nil
    ) -> Attributes {
        switch requested {
        case []: return Attributes(answer: .success, ordered: [], process: nil)
        default: break
        }
        let names = OrderedSet(requested).elements
        let pid = process
        func supplement<Value>(_ read: () throws(AccessibilityError) -> Value) throws(AccessibilityError) -> Result<Value, AccessibilityError> {
            do throws(AccessibilityError) { return .success(try read()) } catch {
                switch error.cause {
                case .cancelled, .noSuchProcess, .notOpen: throw error
                default: return .failure(error)
                }
            }
        }
        do throws(AccessibilityError) {
            let initial = try copyAttributes(names, process: pid, until: deadline, decoding: decoding)
            let batchRefusals: Set<AXError> = [.failure, .attributeUnsupported, .illegalArgument, .notImplemented]
            let discovery: Result<Set<NSAccessibility.Attribute>, AccessibilityError>? =
                switch initial.answer {
                case let answer where batchRefusals.contains(answer):
                    try supplement { () throws(AccessibilityError) in try Set(attributeNames(until: deadline)) }
                default: nil
                }
            let narrowed = discovery?[case: \.success].map { offered in names.filter(offered.contains) } ?? []
            let narrowing: Result<Attributes, AccessibilityError>? =
                switch narrowed.count {
                case 1..<names.count:
                    try supplement { () throws(AccessibilityError) in try copyAttributes(narrowed, process: pid, until: deadline, decoding: decoding).answered() }
                default: nil
                }
            let received = narrowing?[case: \.success] ?? initial
            let candidates: [NSAccessibility.Attribute] =
                switch (received.failure, received.answer) {
                case (nil, .success): names.filter { received.observations[$0]?.isOmitted ?? true }
                case (nil, let refusal) where batchRefusals.contains(refusal): names
                default: []
                }
            let omitted = candidates.filter { retryingOmissions && !required.contains($0) }
            func retry(_ name: NSAccessibility.Attribute) throws(AccessibilityError) -> Result<AttributeObservation<AXElementHandle>, AccessibilityError> {
                try supplement { () throws(AccessibilityError) in
                    let observed = try observeAttribute(name, until: deadline, decoding: decoding)
                    switch observed {
                    case .value, .null, .refused(.noValue), .refused(.attributeUnsupported): return observed
                    default:
                        _ = try observed.requiredValue(process: pid)
                        return observed
                    }
                }
            }
            let demanded = try candidates.filter(required.contains).map { name throws(AccessibilityError) in (name, try retry(name)) }
            let offered =
                switch initial.answer {
                case .success where !omitted.isEmpty: try supplement { () throws(AccessibilityError) in try Set(attributeNames(until: deadline)) }
                default: discovery
                }
            let supplemental = try omitted.map { name throws(AccessibilityError) -> (NSAccessibility.Attribute, Result<AttributeObservation<AXElementHandle>, AccessibilityError>)? in
                switch offered {
                case .success(let names)? where names.contains(name): (name, try retry(name))
                case .failure(let error)?: (name, .failure(error))
                default: nil
                }
            }
            let replies = Dictionary(uniqueKeysWithValues: demanded + supplemental.compactMap(\.self))
            let indexed = replies.compactMapValues { $0[case: \.success] }
            let narrowingErrors = narrowing?[case: \.failure].map { error in
                Dictionary(uniqueKeysWithValues: narrowed.filter { replies[$0] == nil }.map { ($0, error) })
            } ?? [:]
            let failures = narrowingErrors.merging(replies.compactMapValues { $0[case: \.failure] }) { _, latest in latest }
            switch (indexed.isEmpty, failures.isEmpty, received.ordered.map(\.name)) {
            case (true, true, requested): return received
            default:
                let ordered = requested.map { name in (name, indexed[name] ?? received.observations[name] ?? initial.observations[name] ?? .missing) }
                return Attributes(
                    answer: received.answer, ordered: ordered, process: pid, failure: received.failure, recovered: !indexed.isEmpty,
                    slotErrors: failures)
            }
        } catch { return Attributes(answer: .failure, ordered: requested.map { ($0, .refused(.failure)) }, process: pid, failure: error) }
    }

    private func copyAttributes(_ names: [NSAccessibility.Attribute], process: pid_t?, until deadline: ContinuousClock.Instant?, decoding: AttributeDecoding?) throws(AccessibilityError) -> Attributes
    {
        let keys = names.map(\.rawValue) as CFArray
        let (status, values) = try readOutcome(CFArray?.none, until: deadline) { output in unsafe AXUIElementCopyMultipleAttributeValues(self, keys, [], &output) }
        let reply = Attributes(answer: status, names: names, entries: values?.objects, process: process, decoding: decoding)
        switch status {
        case .success where reply.ordered.contains(where: { $0.observation == .unanswered }):
            ProcessRequests.replied(.cannotComplete)
            return reply
        default: return reply
        }
    }
}
