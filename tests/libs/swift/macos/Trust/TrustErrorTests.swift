import CustomDump
import Darwin
import Encoding
import Foundation
import Security
import System
import TestSupport
import Testing

@testable import Trust

// --- [CONSTANTS] -----------------------------------------------------------------------

private let mappedStatusCases: [(status: OSStatus, expected: TrustError.Reason)] = [
    (errSecItemNotFound, .itemNotFound),
    (errSecDuplicateItem, .duplicateItem),
    (errSecAuthFailed, .authenticationFailed),
    (errSecUserCanceled, .userCanceled),
    (errSecInteractionNotAllowed, .interactionNotAllowed),
    (errSecCSStaticCodeNotFound, .security(SecurityStatus(errSecCSStaticCodeNotFound), nil)),
]

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct TrustErrorTests {
    @Test
    func securityStatusExposesDomainCodeAndHumanReadableName() {
        let status = SecurityStatus(errSecItemNotFound)
        expectNoDifference(SecurityStatus.errorDomain, NSOSStatusErrorDomain)
        expectNoDifference(status.errorCode, Int(errSecItemNotFound))
        #expect(!status.name.isEmpty)
        expectNoDifference(status.errorDescription, status.name)
    }

    @Test(arguments: mappedStatusCases)
    func trustErrorMapsOSStatusIntoSpecificReason(status: OSStatus, expected: TrustError.Reason) {
        let error = TrustError(subject: "item", status: status)
        expectNoDifference(error.reason, expected)
    }

    @Test
    func trustErrorMapsCFErrorDomainsAndBridgesUnderlyingError() throws {
        let posixError = CFErrorCreate(nil, kCFErrorDomainPOSIX, CFIndex(ENOENT), nil)
        let mappedPosix = TrustError(subject: "path", cfError: try #require(posixError))
        expectNoDifference(mappedPosix.reason, .system(.noSuchFileOrDirectory))

        let osStatusError = CFErrorCreate(nil, kCFErrorDomainOSStatus, CFIndex(errSecCSUnsigned), nil)
        let mappedStatus = TrustError(subject: "binary", cfError: try #require(osStatusError))
        expectNoDifference(
            mappedStatus.reason,
            .security(SecurityStatus(errSecCSUnsigned), try #require(osStatusError) as NSError),
        )

        let customDomainError = CFErrorCreate(nil, "com.example.custom" as CFString, 42, nil)
        let mappedCustom = TrustError(subject: "custom", cfError: try #require(customDomainError))
        expectNoDifference(mappedCustom.reason, .foundation(try #require(customDomainError) as NSError))

        let selfError = TrustError(subject: "original", reason: .absent)
        expectNoDifference(TrustError(subject: "ignored", selfError), selfError)
        expectNoDifference(TrustError(subject: "posix", Errno.permissionDenied).reason, .system(.permissionDenied))

        let customError = TrustError(subject: "binary", status: errSecCSStaticCodeNotFound) as NSError
        let underlying = customError.userInfo[NSUnderlyingErrorKey] as? SecurityStatus
        expectNoDifference(underlying, SecurityStatus(errSecCSStaticCodeNotFound))
    }

    @Test
    func entitlementsQueryTypedBooleanStringAndStringArrayValues() {
        let entitlements = CodeSignature.Entitlements(
            values: [
                "com.apple.security.get-task-allow": .bool(true),
                "com.apple.application-identifier": .string("TEAM.com.example.app"),
                "keychain-access-groups": .array([.string("TEAM.group"), .integer(1), .string("TEAM.other")]),
                "not-a-bool": .string("true"),
            ]
        )
        #expect(entitlements.bool("com.apple.security.get-task-allow"))
        #expect(!entitlements.bool("not-a-bool"))
        #expect(!entitlements.bool("missing"))
        expectNoDifference(entitlements.string("com.apple.application-identifier"), "TEAM.com.example.app")
        expectNoDifference(entitlements.string("com.apple.security.get-task-allow"), nil)
        expectNoDifference(entitlements.strings("keychain-access-groups"), ["TEAM.group", "TEAM.other"])
        expectNoDifference(entitlements.strings("com.apple.application-identifier"), nil)
    }

    @Test
    func codeSignatureRejectsMissingExecutablePathWithSecurityError() async throws {
        try await withTemporaryDirectory { folder in
            let missing = FilePath(folder.appending(component: "missing-binary").path(percentEncoded: false))
            let thrown = #expect(throws: TrustError.self) {
                _ = try CodeSignature(at: missing)
            }
            expectNoDifference(thrown?.subject, missing.string)
            let isSecurity: Bool =
                switch thrown?.reason {
                    case .security: true
                    default: false
                }
            #expect(isSecurity)
        }
    }
}
