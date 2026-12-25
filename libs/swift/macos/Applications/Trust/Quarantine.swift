internal import CDarwin.Quarantine
internal import CoreServices.LaunchServices
public import Encoding
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public struct Quarantine: Encodable, Hashable, Sendable {
    public enum Kind: CaseIterable, Hashable, RawRepresentable, Sendable {
        case webDownload
        case otherDownload
        case emailAttachment
        case instantMessageAttachment
        case calendarEventAttachment
        case otherAttachment

        public init?(rawValue: String) {
            switch Self.allCases.first(where: { kind in kind.rawValue == rawValue }) {
            case let kind?: self = kind
            case nil: return nil
            }
        }

        public var rawValue: String {
            let constant: CFString =
                switch self {
                case .webDownload: kLSQuarantineTypeWebDownload
                case .otherDownload: kLSQuarantineTypeOtherDownload
                case .emailAttachment: kLSQuarantineTypeEmailAttachment
                case .instantMessageAttachment: kLSQuarantineTypeInstantMessageAttachment
                case .calendarEventAttachment: kLSQuarantineTypeCalendarEventAttachment
                case .otherAttachment: kLSQuarantineTypeOtherAttachment
                }
            return constant as String
        }
    }

    public static let extendedAttributeName: String = unsafe quarantineExtendedAttributeName().map { name in unsafe String(cString: name) } ?? "com.apple.quarantine"

    public let type: OpenEnum<Kind>?
    public let agentName: String?
    public let timeStamp: Date?
}

extension Quarantine {
    init(_ properties: [String: Any]) {
        self.init(
            type: (properties[kLSQuarantineTypeKey as String] as? String).map(OpenEnum.init(rawValue:)), agentName: properties[kLSQuarantineAgentNameKey as String] as? String,
            timeStamp: properties[kLSQuarantineTimeStampKey as String] as? Date)
    }
}
