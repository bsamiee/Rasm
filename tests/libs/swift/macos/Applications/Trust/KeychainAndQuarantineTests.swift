import CoreServices.LaunchServices
import CustomDump
import Encoding
import Foundation
import LocalAuthentication
import Security
import Testing

@testable import Applications

// --- [OPERATIONS] ----------------------------------------------------------------------

struct KeychainAndQuarantineTests {
    @Test func keychainItemAttributesAndOptionsBuildDataProtectionAndFileBasedQueries() throws {
        let generic = KeychainStore.Item.genericPassword(service: "com.example.service", account: "alice")
        let genericQuery = KeychainStore.fileBased.query(generic.attributes, context: nil)
        expectNoDifference(genericQuery[kSecAttrService] as? String, "com.example.service")
        expectNoDifference(genericQuery[kSecAttrAccount] as? String, "alice")

        let minimalKeys = Set(KeychainStore.fileBased.query(KeychainStore.Item.internetPassword(server: "example.com", account: "bob").attributes, context: nil).keys)
        #expect(!minimalKeys.contains(kSecAttrProtocol))
        #expect(!minimalKeys.contains(kSecAttrPort))

        let internet = KeychainStore.Item.internetPassword(server: "example.com", account: "bob", protocol: .https, port: 443)
        let internetQuery = KeychainStore.fileBased.query(internet.attributes, context: nil)
        expectNoDifference(internetQuery[kSecAttrServer] as? String, "example.com")
        expectNoDifference(internetQuery[kSecAttrProtocol] as? String, kSecAttrProtocolHTTPS as String)
        expectNoDifference(internetQuery[kSecAttrPort] as? Int, 443)

        let context = LAContext.nonInteractive
        #expect(context.interactionNotAllowed)
        let protected = KeychainStore.dataProtection(accessGroup: "TEAM.shared", synchronizable: true)
        let protectedQuery = protected.query(generic.attributes, [kSecReturnData: true], context: context)
        expectNoDifference(protectedQuery[kSecUseDataProtectionKeychain] as? Bool, true)
        expectNoDifference(protectedQuery[kSecAttrAccessGroup] as? String, "TEAM.shared")
        expectNoDifference(protectedQuery[kSecAttrSynchronizable] as? Bool, true)
        expectNoDifference(protectedQuery[kSecReturnData] as? Bool, true)
        #expect(protectedQuery[kSecUseAuthenticationContext] as? LAContext === context)

        let biometric = try protected.protection(.whenUnlockedThisDeviceOnly, accessControl: [.biometryCurrentSet])
        #expect(biometric.keys.contains(kSecAttrAccessControl))
        #expect(!biometric.keys.contains(kSecAttrAccessible))
        #expect(Set(genericQuery.keys).isDisjoint(with: [kSecUseDataProtectionKeychain, kSecAttrAccessGroup, kSecAttrSynchronizable, kSecUseAuthenticationContext]))
    }

    @Test func quarantineDecodesKnownAndUnknownKinds() {
        let empty = Quarantine([:])
        expectNoDifference(empty, Quarantine(type: nil, agentName: nil, timeStamp: nil))

        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        let known = Quarantine([kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String, kLSQuarantineAgentNameKey as String: "Safari", kLSQuarantineTimeStampKey as String: timestamp])
        expectNoDifference(known.type, .known(.webDownload))
        expectNoDifference(known.agentName, "Safari")
        expectNoDifference(known.timeStamp, timestamp)

        let unknown = Quarantine([kLSQuarantineTypeKey as String: "LSQuarantineTypeFuture"])
        expectNoDifference(unknown.type, .unknown("LSQuarantineTypeFuture"))
    }
}
