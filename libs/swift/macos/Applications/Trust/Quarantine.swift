internal import CDarwin.Quarantine
internal import CoreServices.LaunchServices
internal import Encoding
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public struct Quarantine: Encodable, Hashable, Sendable {
    public struct Kind: RawRepresentable, Encodable, Hashable, Sendable {
        public static let webDownload = Self(rawValue: kLSQuarantineTypeWebDownload as String)
        public static let otherDownload = Self(rawValue: kLSQuarantineTypeOtherDownload as String)
        public static let emailAttachment = Self(rawValue: kLSQuarantineTypeEmailAttachment as String)
        public static let instantMessageAttachment = Self(rawValue: kLSQuarantineTypeInstantMessageAttachment as String)
        public static let calendarEventAttachment = Self(rawValue: kLSQuarantineTypeCalendarEventAttachment as String)
        public static let otherAttachment = Self(rawValue: kLSQuarantineTypeOtherAttachment as String)

        public let rawValue: String

        public init(rawValue: String) { self.rawValue = rawValue }
    }

    public static let extendedAttributeName: String = unsafe quarantineExtendedAttributeName().map { name in unsafe String(cString: name) } ?? "com.apple.quarantine"

    public let type: Kind?
    public let agentName: String?
    public let agentBundleIdentifier: String?
    public let timeStamp: Date?
    public let originURL: URL?
    public let dataURL: URL?
}

extension Quarantine {
    public init?(of url: URL) throws(ApplicationError) {
        switch try ApplicationError.catching({ try url.currentResourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties }) {
        case let properties?: self.init(properties)
        case nil: return nil
        }
    }

    init(_ properties: [String: Any]) {
        self.init(
            type: (properties[kLSQuarantineTypeKey as String] as? String).map(Kind.init(rawValue:)), agentName: properties[kLSQuarantineAgentNameKey as String] as? String,
            agentBundleIdentifier: properties[kLSQuarantineAgentBundleIdentifierKey as String] as? String, timeStamp: properties[kLSQuarantineTimeStampKey as String] as? Date,
            originURL: properties[kLSQuarantineOriginURLKey as String] as? URL, dataURL: properties[kLSQuarantineDataURLKey as String] as? URL)
    }
}
