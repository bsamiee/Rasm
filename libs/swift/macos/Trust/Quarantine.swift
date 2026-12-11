internal import CoreServices.LaunchServices
internal import DarwinC.Quarantine
public import Encoding
public import Foundation

// --- [MODELS] --------------------------------------------------------------------------

public struct Quarantine: Encodable, Hashable, Sendable {
    public enum Kind: CaseIterable, Hashable, RawRepresentable, Sendable {
        case webDownload
        case otherDownload
        case emailAttachment
        case instantMessageAttachment
        case calendarEventAttachment
        case otherAttachment

        private static let byRawValue: [String: Self] = Dictionary(uniqueKeysWithValues: allCases.map { kind in (kind.rawValue, kind) })

        public init?(rawValue: String) {
            guard let kind = Self.byRawValue[rawValue] else { return nil }
            self = kind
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

    public let type: Lenient<Kind>?
    public let agentName: String?
    public let timeStamp: Date?

    public init(type: Lenient<Kind>?, agentName: String?, timeStamp: Date?) {
        (self.type, self.agentName, self.timeStamp) = (type, agentName, timeStamp)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Quarantine {
    public static var extendedAttributeName: String {
        unsafe quarantineExtendedAttributeName().map { pointer in unsafe String(cString: pointer) } ?? "com.apple.quarantine"
    }

    public static func isExtendedAttribute(_ name: String) -> Bool {
        name == extendedAttributeName
    }

    public init(_ properties: [String: Any]) {
        self.init(
            type: (properties[kLSQuarantineTypeKey as String] as? String).map(Lenient.init(rawValue:)),
            agentName: properties[kLSQuarantineAgentNameKey as String] as? String,
            timeStamp: properties[kLSQuarantineTimeStampKey as String] as? Date,
        )
    }
}
