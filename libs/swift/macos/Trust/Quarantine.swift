internal import CoreServices.LaunchServices
package import Encoding
package import Foundation

// --- [MODELS] --------------------------------------------------------------------------

package struct Quarantine: Encodable, Hashable, Sendable {
    package enum Kind: String, CaseIterable, Sendable {
        case webDownload = "LSQuarantineTypeWebDownload"
        case otherDownload = "LSQuarantineTypeOtherDownload"
        case emailAttachment = "LSQuarantineTypeEmailAttachment"
        case instantMessageAttachment = "LSQuarantineTypeInstantMessageAttachment"
        case calendarEventAttachment = "LSQuarantineTypeCalendarEventAttachment"
        case otherAttachment = "LSQuarantineTypeOtherAttachment"
    }

    package let type: Lenient<Kind>?
    package let agentName: String?
    package let timeStamp: Date?
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Quarantine {
    package init(_ properties: [String: Any]) {
        self.init(
            type: (properties[kLSQuarantineTypeKey as String] as? String).map(Lenient.init(rawValue:)), agentName: properties[kLSQuarantineAgentNameKey as String] as? String,
            timeStamp: properties[kLSQuarantineTimeStampKey as String] as? Date)
    }
}
