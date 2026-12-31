@unsafe @preconcurrency public import ApplicationServices.HIServices
public import CasePaths
@unsafe @preconcurrency internal import CoreFoundation
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable public enum AttributeObservation<Reference: Hashable & Sendable>: Hashable, Sendable {
    case value(AttributeValue<Reference>)
    case refused(AXError)
    case unanswered
    case null
    case missing
    case malformed

    package init(_ failure: AccessibilityError) {
        self =
            switch failure.cause {
            case .accessibility(let status): status.code == .cannotComplete ? .unanswered : .refused(status.code)
            case .notOpen: .refused(.invalidUIElement)
            case .missing, .absent: .missing
            case .null: .null
            case .malformed: .malformed
            default: .unanswered
            }
    }

    // --- [PROJECTIONS]

    package var projected: AttributeValue<Reference>? {
        switch self {
        case .value(let value): value
        case .refused(let status) where !status.isAbsent: .refused(error: .known(status))
        default: nil
        }
    }

    var failure: AccessibilityError? { AccessibilityError.failure { () throws(AccessibilityError) in _ = try requiredValue() } }
    var isOmitted: Bool { [.null, .missing, .refused(.noValue)].contains(self) }

    package func value() throws(AccessibilityError) -> AttributeValue<Reference>? {
        switch self {
        case .null, .refused(.noValue), .refused(.attributeUnsupported): nil
        default: try requiredValue()
        }
    }

    package func requiredValue() throws(AccessibilityError) -> AttributeValue<Reference> {
        switch self {
        case .value(let value): value
        case .refused(let status): throw status.responseError()
        case .unanswered: throw AXError.cannotComplete.responseError()
        case .null: throw .null
        case .missing: throw .missing
        case .malformed: throw .malformed
        }
    }

    func offeredValue() throws(AccessibilityError) -> AttributeValue<Reference>? {
        switch self {
        case .refused(let status) where status.isAbsent: nil
        default: try requiredValue()
        }
    }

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
    private enum CodingKeys: String, CodingKey {
        case tag = "_tag"
        case value, code
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .value(let value):
            try container.encode("value", forKey: .tag)
            try container.encode(value, forKey: .value)
        case .refused(let status):
            try container.encode("refused", forKey: .tag)
            try container.encode(status.rawValue, forKey: .code)
        case .unanswered: try container.encode("unanswered", forKey: .tag)
        case .null: try container.encode("null", forKey: .tag)
        case .missing: try container.encode("missing", forKey: .tag)
        case .malformed: try container.encode("malformed", forKey: .tag)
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
                case .refused(.known(let status))?: Self(answer: status, raw: nil)
                case let decoded?: .value(decoded)
                case nil: .malformed
                }
            case (.success, nil): .missing
            case (.cannotComplete, _): .unanswered
            case (let status, _): .refused(status)
            }
    }
}
