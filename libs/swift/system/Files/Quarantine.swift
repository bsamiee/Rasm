import CoreServices
package import Encoding
package import Foundation

// --- [MODELS] --------------------------------------------------------------------------

package struct Quarantine: Encodable, Hashable, Sendable {
    package enum Kind: CaseIterable, Hashable, RawRepresentable, Sendable {
        case webDownload
        case otherDownload
        case emailAttachment
        case instantMessageAttachment
        case calendarEventAttachment
        case otherAttachment

        package init?(rawValue: String) {
            guard let kind = Self.allCases.first(where: { kind in kind.rawValue == rawValue }) else { return nil }
            self = kind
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

    package let type: Lenient<Kind>?
    package let agentName: String?
    package let timeStamp: Date?
}

extension Quarantine {
    package init(_ properties: [String: Any]) {
        self.init(
            type: (properties[kLSQuarantineTypeKey as String] as? String).map { type in Lenient(rawValue: type) },
            agentName: properties[kLSQuarantineAgentNameKey as String] as? String,
            timeStamp: properties[kLSQuarantineTimeStampKey as String] as? Date,
        )
    }
}
