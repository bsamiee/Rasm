import CoreServices.LaunchServices
import CustomDump
import Foundation
import Testing

@testable import Applications

// --- [TESTS] ---------------------------------------------------------------------------

struct QuarantineTests {
    @Test func keepsAKindThisReleaseDoesNotName() throws {
        let stamped = Date(timeIntervalSince1970: 1_700_000_000)
        let known = Quarantine([kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String, kLSQuarantineAgentNameKey as String: "Safari", kLSQuarantineTimeStampKey as String: stamped])
        expectNoDifference(known, Quarantine(type: .webDownload, agentName: "Safari", timeStamp: stamped))
        let later = Quarantine([kLSQuarantineTypeKey as String: "LSQuarantineTypeFuture"])
        expectNoDifference(String(decoding: try JSONEncoder().encode(later), as: UTF8.self), #"{"type":"LSQuarantineTypeFuture"}"#)
    }
}
