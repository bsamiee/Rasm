import CustomDump
import Darwin
import Encoding
import Errors
import Foundation
import Processes
import Security
import System
import TestSupport
import Testing

@testable import Trust

// --- [CONSTANTS] -----------------------------------------------------------------------

private let mappedStatusCases: [(status: OSStatus, expected: TrustReason)] = [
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
    func trustErrorMapsOSStatusIntoSpecificReason(status: OSStatus, expected: TrustReason) {
        let error = DomainError<TrustReason>(subject: "item", status: status)
        expectNoDifference(error.reason, expected)
    }

    @Test
    func trustErrorMapsCFErrorDomainsAndBridgesUnderlyingError() throws {
        let posixError = CFErrorCreate(nil, kCFErrorDomainPOSIX, CFIndex(ENOENT), nil)
        let mappedPosix = DomainError<TrustReason>(subject: "path", cfError: try #require(posixError))
        expectNoDifference(mappedPosix.reason, .system(.noSuchFileOrDirectory))

        let osStatusError = CFErrorCreate(nil, kCFErrorDomainOSStatus, CFIndex(errSecCSUnsigned), nil)
        let mappedStatus = DomainError<TrustReason>(subject: "binary", cfError: try #require(osStatusError))
        expectNoDifference(
            mappedStatus.reason,
            .security(SecurityStatus(errSecCSUnsigned), try #require(osStatusError) as NSError),
        )

        let customDomainError = CFErrorCreate(nil, "com.example.custom" as CFString, 42, nil)
        let mappedCustom = DomainError<TrustReason>(subject: "custom", cfError: try #require(customDomainError))
        expectNoDifference(mappedCustom.reason, .foundation(try #require(customDomainError) as NSError))

        let selfError = DomainError<TrustReason>(subject: "original", reason: .absent)
        expectNoDifference(DomainError<TrustReason>(subject: "ignored", selfError), selfError)
        expectNoDifference(DomainError<TrustReason>(subject: "posix", Errno.permissionDenied).reason, .system(.permissionDenied))

        let customError = DomainError<TrustReason>(subject: "binary", status: errSecCSStaticCodeNotFound) as NSError
        let underlying = customError.userInfo[NSUnderlyingErrorKey] as? SecurityStatus
        expectNoDifference(underlying, SecurityStatus(errSecCSStaticCodeNotFound))
    }

    @Test
    func entitlementsQueryTypedBooleanStringAndStringArrayValues() throws {
        let entitlements = CodeSignature.Entitlements(
            values: [
                "com.apple.security.get-task-allow": .bool(true),
                "com.apple.security.app-sandbox": .bool(false),
                "com.apple.application-identifier": .string("TEAM.com.example.app"),
                "keychain-access-groups": .array([.string("TEAM.group"), .integer(1), .string("TEAM.other")]),
                "not-a-bool": .string("true"),
            ]
        )
        expectNoDifference(entitlements.bool("com.apple.security.get-task-allow"), true)
        expectNoDifference(entitlements.bool("com.apple.security.app-sandbox"), false)
        expectNoDifference(entitlements.bool("not-a-bool"), nil)
        expectNoDifference(entitlements.bool("missing"), nil)
        expectNoDifference(entitlements.string("com.apple.application-identifier"), "TEAM.com.example.app")
        expectNoDifference(entitlements.string("com.apple.security.get-task-allow"), nil)
        expectNoDifference(entitlements.strings("keychain-access-groups"), ["TEAM.group", "TEAM.other"])
        expectNoDifference(entitlements.strings("com.apple.application-identifier"), nil)

        let decoded = try CodeSignature.decodeEntitlements(
            [
                "enabled": NSNumber(value: true),
                "disabled": NSNumber(value: false),
                "count": NSNumber(value: 42),
                "ratio": NSNumber(value: 1.5),
                "groups": ["a", "b"],
            ],
            subject: "test",
        )
        expectNoDifference(decoded["enabled"], .bool(true))
        expectNoDifference(decoded["disabled"], .bool(false))
        expectNoDifference(decoded["count"], .integer(42))
        expectNoDifference(decoded["ratio"], .number(1.5))
        expectNoDifference(decoded["groups"], .array([.string("a"), .string("b")]))

        expectNoDifference(
            CodeSignature.VerificationOptions.standard,
            [.strict, .allArchitectures, .nestedCode, .trustedAnchors],
        )
    }

    @Test
    func runningInspectsCurrentProcessViaStaticCodeWithoutUnsafeDowncast() throws {
        let running = try CodeSignature.running(of: ProcessInstance.current())
        #expect(!running.location.path(percentEncoded: false).isEmpty)
    }

    @Test
    func codeSignatureRejectsMissingExecutablePathWithSecurityError() async throws {
        try await withTemporaryDirectory { folder in
            let missing = FilePath(folder.appending(component: "missing-binary").path(percentEncoded: false))
            let thrown = #expect(throws: DomainError<TrustReason>.self) {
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
