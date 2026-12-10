import CoreServices.LaunchServices
internal import DarwinC.Quarantine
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

        private static let byRawValue: [String: Self] = Dictionary(uniqueKeysWithValues: allCases.map { kind in (kind.rawValue, kind) })

        package init?(rawValue: String) {
            guard let kind = Self.byRawValue[rawValue] else { return nil }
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

    package init(type: Lenient<Kind>?, agentName: String?, timeStamp: Date?) {
        (self.type, self.agentName, self.timeStamp) = (type, agentName, timeStamp)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Quarantine {
    package static var extendedAttributeName: String {
        unsafe quarantineExtendedAttributeName().map { pointer in unsafe String(cString: pointer) } ?? "com.apple.quarantine"
    }

    package static func isExtendedAttribute(_ name: String) -> Bool {
        name == extendedAttributeName
    }

    package init(_ properties: [String: Any]) {
        self.init(
            type: (properties[kLSQuarantineTypeKey as String] as? String).map(Lenient.init(rawValue:)),
            agentName: properties[kLSQuarantineAgentNameKey as String] as? String,
            timeStamp: properties[kLSQuarantineTimeStampKey as String] as? Date,
        )
    }
}
