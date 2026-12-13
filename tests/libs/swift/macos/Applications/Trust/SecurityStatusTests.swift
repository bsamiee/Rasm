import CasePathsCore
import CustomDump
import Darwin
internal import Encoding
import Foundation
import Processes
import Security
import System
import Testing
import TestingSupport

@testable import Applications

// --- [CONSTANTS] -----------------------------------------------------------------------

private let mappedStatusCases: [(status: OSStatus, expected: ApplicationError.Reason)] = [
    (errSecItemNotFound, .itemNotFound), (errSecDuplicateItem, .duplicateItem), (errSecAuthFailed, .authenticationFailed), (errSecUserCanceled, .userCanceled),
    (errSecInteractionNotAllowed, .interactionNotAllowed), (errSecCSStaticCodeNotFound, .security(SecurityStatus(errSecCSStaticCodeNotFound), nil))
]

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite struct SecurityStatusTests {
    @Test func securityStatusExposesDomainCodeAndHumanReadableName() {
        let status = SecurityStatus(errSecItemNotFound)
        expectNoDifference(SecurityStatus.errorDomain, NSOSStatusErrorDomain)
        expectNoDifference(status.errorCode, Int(errSecItemNotFound))
        #expect(!status.name.isEmpty)
        expectNoDifference(status.errorDescription, status.name)
    }

    @Test(arguments: mappedStatusCases) func securityStatusMapsIntoSpecificReason(status: OSStatus, expected: ApplicationError.Reason) {
        let error = ApplicationError(security: status)
        expectNoDifference(error.reason.wireCase.label, expected.wireCase.label)
        expectNoDifference(error.reason.wireCase.values, expected.wireCase.values)
    }

    @Test func securityErrorsMapCFErrorDomainsAndBridgeUnderlyingError() throws {
        let posixError = CFErrorCreate(nil, kCFErrorDomainPOSIX, CFIndex(ENOENT), nil)
        let mappedPosix = ApplicationError(security: try #require(posixError))
        expectNoDifference(mappedPosix.reason[case: \.system], .noSuchFileOrDirectory)

        let osStatusError = CFErrorCreate(nil, kCFErrorDomainOSStatus, CFIndex(errSecCSUnsigned), nil)
        let mappedStatus = ApplicationError(security: try #require(osStatusError))
        let security: (status: SecurityStatus, native: NSError?)? =
            switch mappedStatus.reason {
            case .security(let status, let native): (status, native)
            default: nil
            }
        expectNoDifference(security?.status, SecurityStatus(errSecCSUnsigned))
        expectNoDifference(security?.native, try #require(osStatusError) as NSError)

        let customDomainError = CFErrorCreate(nil, "com.example.custom" as CFString, 42, nil)
        let mappedCustom = ApplicationError(security: try #require(customDomainError))
        expectNoDifference(mappedCustom.reason[case: \.foundation], try #require(customDomainError) as NSError)

        let selfError = ApplicationError(.invalidData)
        #expect(ApplicationError(selfError).reason.is(\.invalidData))
        expectNoDifference(ApplicationError(Errno.permissionDenied).reason[case: \.system], .permissionDenied)

        let customError = ApplicationError(security: errSecCSStaticCodeNotFound) as NSError
        let underlying = customError.userInfo[NSUnderlyingErrorKey] as? SecurityStatus
        expectNoDifference(underlying, SecurityStatus(errSecCSStaticCodeNotFound))
    }

    @Test func entitlementsQueryTypedBooleanStringAndStringArrayValues() throws {
        let entitlements = CodeSignature.Entitlements(values: [
            "com.apple.security.get-task-allow": .bool(true), "com.apple.security.app-sandbox": .bool(false), "com.apple.application-identifier": .string("TEAM.com.example.app"),
            "keychain-access-groups": .array([.string("TEAM.group"), .integer(1), .string("TEAM.other")]), "not-a-bool": .string("true")
        ])
        expectNoDifference(entitlements.bool("com.apple.security.get-task-allow"), true)
        expectNoDifference(entitlements.bool("com.apple.security.app-sandbox"), false)
        expectNoDifference(entitlements.bool("not-a-bool"), nil)
        expectNoDifference(entitlements.bool("missing"), nil)
        expectNoDifference(entitlements.string("com.apple.application-identifier"), "TEAM.com.example.app")
        expectNoDifference(entitlements.string("com.apple.security.get-task-allow"), nil)
        expectNoDifference(entitlements.strings("keychain-access-groups"), ["TEAM.group", "TEAM.other"])
        expectNoDifference(entitlements.strings("com.apple.application-identifier"), nil)

        let decoded = try CodeSignature.decodeEntitlements([
            "enabled": NSNumber(value: true), "disabled": NSNumber(value: false), "count": NSNumber(value: 42), "ratio": NSNumber(value: 1.5), "groups": ["a", "b"]
        ])
        expectNoDifference(decoded["enabled"], .bool(true))
        expectNoDifference(decoded["disabled"], .bool(false))
        expectNoDifference(decoded["count"], .integer(42))
        expectNoDifference(decoded["ratio"], .number(1.5))
        expectNoDifference(decoded["groups"], .array([.string("a"), .string("b")]))
    }

    @Test func runningInspectsCurrentProcessViaStaticCodeWithoutUnsafeDowncast() throws {
        let running = try CodeSignature.running(of: ProcessInstance.current())
        #expect(!running.location.path(percentEncoded: false).isEmpty)
    }

    @Test(.temporaryDirectory) func codeSignatureRejectsMissingExecutablePathWithSecurityError() throws {
        let folder = try #require(TemporaryDirectory.current)
        let missing = FilePath(folder.appending(component: "missing-binary").path(percentEncoded: false))
        let thrown = #expect(throws: ApplicationError.self) { _ = try CodeSignature.of(missing) }
        let isSecurity: Bool =
            switch thrown?.reason {
            case .security: true
            default: false
            }
        #expect(isSecurity)
    }
}
