internal import CasePathsCore
internal import CustomDump
internal import Encoding
internal import Foundation
internal import LightweightCodeRequirements
internal import Processes
internal import Security
internal import System
internal import TestSupport
internal import Testing

@testable internal import Applications

// --- [FIXTURES] ------------------------------------------------------------------------

private let ended = ProcessInstance(pid: .max, started: 1)

private let calls: [(name: String, call: @Sendable () async throws -> Void)] = [
    ("reading a file", { _ = try await CodeSignature(of: TemporaryFolder.current.path.appending("missing")) }),
    ("validating a file", { try await CodeSignature.validate(TemporaryFolder.current.path.appending("missing")) }), ("reading a process", { _ = try await ended.codeSignature() }),
    ("validating a process", { try await ended.validateCode() })
]

private let (earlier, later) = (Date(timeIntervalSince1970: 1_700_000_000), Date(timeIntervalSince1970: 1_800_000_000))

private let dates: [(fields: [String: any Sendable], signed: CodeSignature.SigningDate?)] = [
    ([kSecCodeInfoTimestamp as String: later, kSecCodeInfoTime as String: earlier], .certified(later)), ([kSecCodeInfoTime as String: earlier], .stated(earlier)), ([:], nil)
]

private let periods: [(start: Date?, end: Date?, validity: Range<Date>?)] = [(earlier, later, earlier..<later), (later, earlier, nil), (nil, later, nil), (earlier, nil, nil)]

private let requiredFields: [String: any Sendable] = [
    kSecCodeInfoIdentifier as String: "com.apple.tool", kSecCodeInfoFlags as String: UInt32(0), kSecCodeInfoCdHashes as String: [Data([1])], kSecCodeInfoUnique as String: Data([1])
]

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct CodeSignatureTests {
    private var location: URL { get throws { try TemporaryFolder.current.url.appending(component: "tool") } }

    // --- [CALLS]

    @Test(arguments: calls) @MainActor func leavesTheMainActorFree(_: String, call: @escaping @Sendable () async throws -> Void) async {
        var order: [String] = []
        let check = Task.immediate { @MainActor in
            _ = await Result { try await call() }
            order.append("checked")
        }
        order.append("answered")
        await check.value
        expectNoDifference(order, ["answered", "checked"])
    }

    // --- [FILES]

    @Test func anUnsignedFileReadsAsUnsignedAndFailsValidation() async throws {
        let unsigned = try TemporaryFolder.current.path.appending("notes.txt")
        try Data("notes".utf8).write(to: TemporaryFolder.current.url.appending(component: "notes.txt"))
        #expect(try await CodeSignature(of: unsigned) == nil)
        let refusal = try await #require(throws: ApplicationError.self) { try await CodeSignature.validate(unsigned) }
        expectNoDifference(refusal[case: \.security]?.0, SecurityStatus(errSecCSUnsigned))
        expectNoDifference(refusal[case: \.security]?.1?.code, Int(errSecCSUnsigned))
        let missing = unsigned.removingLastComponent().appending("missing")
        let absent = ApplicationError.security(SecurityStatus(errSecCSStaticCodeNotFound), nil)
        await #expect(throws: absent) { try await CodeSignature(of: missing) }
        await #expect(throws: absent) { try await CodeSignature.validate(missing) }
    }

    @Test func validationAcceptsCodeSignedOutsideTheSystemTrustStore() { #expect(!SecCSFlags.standardValidation.contains(.checkTrustedAnchors)) }

    // --- [FIELDS]

    @Test(arguments: [true, false]) func theAnchorAloneIdentifiesAppleCode(anchored: Bool) throws {
        let signature = try CodeSignature(requiredFields, location: location, designatedRequirement: nil, isApple: anchored)
        expectNoDifference(signature.identifier, "com.apple.tool")
        expectNoDifference(signature.isApple, anchored)
    }

    @Test(arguments: dates) func prefersTheDateATimestampAuthorityCertified(fields: [String: any Sendable], signed: CodeSignature.SigningDate?) throws {
        let signature = try CodeSignature(requiredFields.merging(fields) { value, _ in value }, location: location, designatedRequirement: nil, isApple: false)
        expectNoDifference(signature.signed, signed)
    }

    @Test(arguments: [[:], [kSecCodeInfoFlags as String: "not-flags"]] as [[String: any Sendable]]) func aFieldSecurityLeavesOutOrMistypesIsNoSignature(fields: [String: any Sendable]) {
        let reported = fields.isEmpty ? fields : requiredFields.merging(fields) { _, stated in stated }
        #expect(throws: ApplicationError.invalidData) { try CodeSignature(reported, location: location, designatedRequirement: nil, isApple: false) }
    }

    @Test(arguments: periods) func readsNoPeriodFromACertificateThatEndsBeforeItStarts(start: Date?, end: Date?, validity: Range<Date>?) {
        expectNoDifference(CodeSignature.Certificate.validity(from: start, until: end), validity)
    }

    @Test func entitlementsKeepAFlagApartFromANumber() throws {
        let entitlements = try CodeSignature.Entitlements([
            "enabled": NSNumber(value: true), "count": NSNumber(value: 1), "team": "TEAM.com.example.app", "groups": ["TEAM.group", NSNumber(value: 1), "TEAM.other"]
        ])
        expectNoDifference([entitlements.bool("enabled"), entitlements.bool("count"), entitlements.bool("team"), entitlements.bool("missing")], [true, nil, nil, nil])
        expectNoDifference(entitlements.values["count"], .integer(1))
        expectNoDifference([entitlements.string("team"), entitlements.string("enabled")], ["TEAM.com.example.app", nil])
        expectNoDifference(entitlements.strings("groups"), ["TEAM.group", "TEAM.other"])
        expectNoDifference(entitlements.strings("team"), nil)
    }

    @Test func refusesEntitlementsThatNestPastTheirLimit() throws {
        let nested = { (levels: Int) in (1..<levels).reduce([String: Any]()) { inner, _ in ["inner": inner] } }
        expectNoDifference(Array(try CodeSignature.Entitlements(nested(128)).values.keys), ["inner"])
        #expect(throws: ApplicationError.invalidData) { try CodeSignature.Entitlements(nested(129)) }
    }

    // --- [PROCESSES]

    @Test func anEndedProcessMeetsNoRequirementAndHasNoRunningCode() async throws {
        expectNoDifference(try ended.satisfies(ProcessCodeRequirement.allOf { TeamIdentifier("ABCDE12345") }), false)
        await #expect(throws: ApplicationError.system(.noSuchProcess)) { try await ended.runningCode() }
    }
}
