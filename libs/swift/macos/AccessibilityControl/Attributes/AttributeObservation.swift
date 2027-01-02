@unsafe @preconcurrency public import ApplicationServices.HIServices
public import CasePaths
@unsafe @preconcurrency internal import CoreFoundation
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @dynamicMemberLookup public enum AttributeObservation<Reference: Hashable & Sendable>: Hashable, Sendable {
    case value(AttributeValue<Reference>)
    case refused(AXError)
    case unanswered
    case null
    case missing
    case malformed

    package init(_ failure: AccessibilityError) {
        self =
            switch failure {
            case .accessibility(let status): Self(refusal: status.code)
            case .notOpen: .refused(.invalidUIElement)
            case .missing, .absent: .missing
            case .null: .null
            case .malformed: .malformed
            case .privacy, .system, .foundation, .unsupported, .incomplete, .invalidValue, .unanswered, .unansweredMayHaveRun, .noSuchProcess, .unresponsive, .circuitOpen, .cancelled: .unanswered
            }
    }

    private init(refusal: AXError) {
        self =
            switch refusal {
            case .success: .malformed
            case .cannotComplete: .unanswered
            default: .refused(refusal)
            }
    }

    // --- [PROJECTIONS]

    private var outcome: Result<AttributeValue<Reference>, AccessibilityError> {
        switch self {
        case .value(let value): .success(value)
        case .refused(let status): .failure(status.responseError())
        case .unanswered: .failure(AXError.cannotComplete.responseError())
        case .null: .failure(.null)
        case .missing: .failure(.missing)
        case .malformed: .failure(.malformed)
        }
    }

    package var projected: AttributeValue<Reference>? { self[case: \.value] ?? self[case: \.refused].flatMap { $0.isAbsent ? nil : .refused(error: .known($0)) } }

    var failure: AccessibilityError? { outcome.failure }
    var isOmitted: Bool { self == .null || self == .missing || self == .refused(.noValue) }

    package func value() throws(AccessibilityError) -> AttributeValue<Reference>? { self == .null || self == .refused(.noValue) || self == .refused(.attributeUnsupported) ? nil : try outcome.get() }

    package func requiredValue() throws(AccessibilityError) -> AttributeValue<Reference> { try outcome.get() }

    func offeredValue() throws(AccessibilityError) -> AttributeValue<Reference>? { self[case: \.refused]?.isAbsent == true ? nil : try outcome.get() }

    // --- [REFERENCES]

    public func map<Other: Hashable & Sendable, Failure: Error>(_ transform: (Reference) throws(Failure) -> Other) throws(Failure) -> AttributeObservation<Other> {
        try remapping { value throws(Failure) in try value.map(transform) }
    }

    public func compactMap<Other: Hashable & Sendable>(_ transform: (Reference) -> Other?) -> AttributeObservation<Other> { remapping { value in value.compactMap(transform) } }
    public func resolving<Other: Hashable & Sendable>(_ transform: (Reference) -> Other?) -> AttributeObservation<Other> { remapping { value in value.resolving(transform) } }

    func binding<Other: Hashable & Sendable>(_ bind: (Reference) -> Result<Other, AccessibilityError>?) -> (observation: AttributeObservation<Other>, failures: [Int: AccessibilityError]) {
        let bound = self[case: \.value]?.binding(bind)
        return (remapping { _ in bound?.value }, bound?.failures ?? [:])
    }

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

extension AttributeObservation: Encodable where Reference: Encodable {
    public func encode(to encoder: any Encoder) throws(any Error) {
        var container = encoder.container(keyedBy: StringCodingKey.self)
        let tag: StringCodingKey = "_tag"
        switch self {
        case .value(let value):
            try container.encode("value", forKey: tag)
            try container.encode(value, forKey: "value")
        case .refused(let status):
            try container.encode("refused", forKey: tag)
            try container.encode(status.rawValue, forKey: "code")
        case .unanswered: try container.encode("unanswered", forKey: tag)
        case .null: try container.encode("null", forKey: tag)
        case .missing: try container.encode("missing", forKey: tag)
        case .malformed: try container.encode("malformed", forKey: tag)
        }
    }
}

extension AttributeObservation<AXElementHandle> {
    init(answer: AXError, raw: CFTypeRef?, decoding: AttributeDecoding = .init()) {
        self =
            switch (answer, raw) {
            case (.success, let value?):
                switch AttributeValue<AXElementHandle>.decode(value, decoding: decoding) {
                case .null?: .null
                case .refused(.known(let status))?: Self(refusal: status)
                case let decoded?: .value(decoded)
                case nil: .malformed
                }
            case (.success, nil): .missing
            case (let status, _): Self(refusal: status)
            }
    }
}
