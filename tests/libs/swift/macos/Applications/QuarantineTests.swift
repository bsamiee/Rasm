internal import CoreServices.LaunchServices
internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import Applications

// --- [TESTS] ---------------------------------------------------------------------------

struct QuarantineTests {
    @Test func preservesKnownFieldsAndUnknownKinds() throws {
        let stamped = Date(timeIntervalSince1970: 1_700_000_000)
        let origin = URL(string: "https://example.com/releases")
        let data = URL(string: "https://cdn.example.com/app.dmg")
        let known = Quarantine([
            kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String, kLSQuarantineAgentNameKey as String: "Safari", kLSQuarantineAgentBundleIdentifierKey as String: "com.apple.Safari",
            kLSQuarantineTimeStampKey as String: stamped, kLSQuarantineOriginURLKey as String: origin as Any, kLSQuarantineDataURLKey as String: data as Any
        ])
        expectNoDifference(known, Quarantine(type: .webDownload, agentName: "Safari", agentBundleIdentifier: "com.apple.Safari", timeStamp: stamped, originURL: origin, dataURL: data))
        let later = Quarantine([kLSQuarantineTypeKey as String: "LSQuarantineTypeFuture"])
        expectNoDifference(String(decoding: try JSONEncoder().encode(later), as: UTF8.self), #"{"type":"LSQuarantineTypeFuture"}"#)
    }
}
