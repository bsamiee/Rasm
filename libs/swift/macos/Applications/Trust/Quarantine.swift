internal import CDarwin.Quarantine
internal import CoreServices.LaunchServices
package import Encoding
package import Foundation

// --- [MODELS] --------------------------------------------------------------------------

package struct Quarantine: Encodable, Hashable, Sendable {
    // --- [TYPES]

    package enum Kind: CaseIterable, Hashable, RawRepresentable, Sendable {
        case webDownload
        case otherDownload
        case emailAttachment
        case instantMessageAttachment
        case calendarEventAttachment
        case otherAttachment

        package init?(rawValue: String) {
            switch Self.allCases.first(where: { kind in kind.rawValue == rawValue }) {
            case let kind?: self = kind
            case nil: return nil
            }
        }

        package var rawValue: String {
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

    // --- [CONSTANTS]

    package static let extendedAttributeName: String = unsafe quarantineExtendedAttributeName().map { name in unsafe String(cString: name) } ?? "com.apple.quarantine"

    // --- [STATE]

    package let type: Lenient<Kind>?
    package let agentName: String?
    package let timeStamp: Date?

    package init(type: Lenient<Kind>?, agentName: String?, timeStamp: Date?) { (self.type, self.agentName, self.timeStamp) = (type, agentName, timeStamp) }

    // --- [DECODING]

    package init(_ properties: [String: Any]) {
        self.init(
            type: (properties[kLSQuarantineTypeKey as String] as? String).map(Lenient.init(rawValue:)), agentName: properties[kLSQuarantineAgentNameKey as String] as? String,
            timeStamp: properties[kLSQuarantineTimeStampKey as String] as? Date)
    }
}
