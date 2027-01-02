internal import CasePathsCore
internal import Concurrency
internal import CustomDump
internal import Darwin
internal import Encoding
internal import Files
internal import Foundation
internal import LightweightCodeRequirements
internal import Processes
internal import Security
internal import System
internal import TestSupport
internal import Testing

@testable internal import Applications

// --- [FIXTURES] ------------------------------------------------------------------------

private func exitedChild() async throws(any Error) -> ProcessInstance {
    let child = try ProcessInstance.spawn(executable: "/usr/bin/true", environment: [:], workingDirectory: TemporaryFolder.current.path)
    _ = await child.exit.outcome()
    return child.process
}

private let calls: [(name: String, call: @Sendable (ProcessInstance) async throws(any Error) -> Void)] = [
    ("reading a file", { _ in _ = try await CodeSignature(of: TemporaryFolder.current.path.appending("missing")) }),
    ("validating a file", { _ in try await CodeSignature.validate(TemporaryFolder.current.path.appending("missing")) }), ("reading a process", { _ = try await RunningCode.process($0).signature() }),
    ("validating a process", { try await RunningCode.process($0).validate() })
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

    @Test(arguments: calls) @MainActor func leavesTheMainActorFree(_: String, call: @escaping @Sendable (ProcessInstance) async throws(any Error) -> Void) async throws(any Error) {
        let child = try await exitedChild()
        var order: [String] = []
        let check = Task.immediate { @MainActor in
            _ = await Result { try await call(child) }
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
        let refusal = try await #require(throws: SecurityError.self) { try await CodeSignature.validate(unsigned) }
        expectNoDifference(refusal[case: \.status]?.0, SecurityStatus(errSecCSUnsigned))
        expectNoDifference(refusal[case: \.status]?.1?.code, Int(errSecCSUnsigned))
        let missing = unsigned.removingLastComponent().appending("missing")
        let absent = SecurityError.status(SecurityStatus(errSecCSStaticCodeNotFound), nil)
        await #expect(throws: absent) { try await CodeSignature(of: missing) }
        await #expect(throws: absent) { try await CodeSignature.validate(missing) }
    }

    // --- [FIELDS]

    @Test(arguments: [true, false]) func thePlatformCategoryIsIndependentOfTheSigningIdentifier(platform: Bool) throws {
        let signature = try CodeSignature(requiredFields, location: location, designatedRequirement: CodeRequirement(#"identifier "com.apple.tool""#), isPlatform: platform)
        expectNoDifference(signature.identifier, "com.apple.tool")
        expectNoDifference(signature.isPlatform, platform)
    }

    @Test(arguments: dates) func prefersTheDateATimestampAuthorityCertified(fields: [String: any Sendable], signed: CodeSignature.SigningDate?) throws {
        let signature = try CodeSignature(
            requiredFields.merging(fields) { value, _ in value }, location: location, designatedRequirement: CodeRequirement(#"identifier "com.apple.tool""#), isPlatform: false)
        expectNoDifference(signature.signed, signed)
        expectNoDifference(signature.timestamp, fields[kSecCodeInfoTimestamp as String] as? Date)
        expectNoDifference(signature.signingTime, fields[kSecCodeInfoTime as String] as? Date)
    }

    @Test(arguments: [[:], [kSecCodeInfoFlags as String: "not-flags"]] as [[String: any Sendable]]) func aFieldSecurityLeavesOutOrMistypesIsNoSignature(fields: [String: any Sendable]) {
        let reported = fields.isEmpty ? fields : requiredFields.merging(fields) { _, stated in stated }
        #expect(throws: SecurityError.invalidData) { try CodeSignature(reported, location: location, designatedRequirement: CodeRequirement(#"identifier "com.apple.tool""#), isPlatform: false) }
    }

    @Test(arguments: periods) func readsNoPeriodFromACertificateThatEndsBeforeItStarts(start: Date?, end: Date?, validity: Range<Date>?) {
        expectNoDifference(CodeSignature.Certificate.validity(from: start, until: end), validity)
    }

    @Test func entitlementsKeepAFlagApartFromANumber() throws {
        let entitlements = try CodeSignature.Entitlements([
            "enabled": NSNumber(value: true), "count": NSNumber(value: 1), "team": "TEAM.com.example.app", "groups": ["TEAM.group", NSNumber(value: 1), "TEAM.other"]
        ])
        expectNoDifference(try entitlements.value(Bool.self, forKey: "enabled"), true)
        expectNoDifference(try entitlements.value(Bool.self, forKey: "missing"), nil)
        #expect(throws: SecurityError.invalidData) { try entitlements.value(Bool.self, forKey: "count") }
        expectNoDifference(entitlements.values["count"], .integer(1))
        expectNoDifference(try entitlements.value(String.self, forKey: "team"), "TEAM.com.example.app")
        #expect(throws: SecurityError.invalidData) { try entitlements.value([String].self, forKey: "groups") }
        expectNoDifference(entitlements.values["groups"]?.array?.compactMap(\.string), ["TEAM.group", "TEAM.other"])
    }

    @Test func aBooleanCannotStandForTheSignatureFlags() throws {
        let fields = requiredFields.merging([kSecCodeInfoFlags as String: NSNumber(value: true)]) { _, value in value }
        let requirement = try CodeRequirement(#"identifier "com.apple.tool""#)
        #expect(throws: SecurityError.invalidData) { try CodeSignature(fields, location: location, designatedRequirement: requirement, isPlatform: false) }
    }

    @Test func refusesEntitlementsThatNestPastTheirLimit() throws {
        let nested = { (levels: Int) in (1..<levels).reduce([String: Any]()) { inner, _ in ["inner": inner] } }
        expectNoDifference(Array(try CodeSignature.Entitlements(nested(128)).values.keys), ["inner"])
        #expect(throws: SecurityError.invalidData) { try CodeSignature.Entitlements(nested(129)) }
    }

    // --- [PROCESSES]

    @Test func aSocketIdentifiesTheExecutionThatConnectedIt() throws {
        var sockets: [Int32] = [-1, -1]
        _ = try fileCall { unsafe socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) }
        let peer = OwnedFileDescriptor(FileDescriptor(rawValue: sockets[0]))
        let local = OwnedFileDescriptor(FileDescriptor(rawValue: sockets[1]))
        defer { extendLifetime(peer) }
        expectNoDifference(try RunningCode(peerOf: local.descriptor), try .current())
    }

    @Test func aReusedProcessNumberNeverExposesTheReplacementToAReader() async throws {
        let current = try ProcessInstance.current()
        let previous = ProcessInstance(pid: current.pid, started: current.started - 1)
        await #expect(throws: SecurityError.system(.noSuchProcess)) {
            try await RunningCode.process(previous).withCode { _ throws(SecurityError) -> Void in Issue.record("Received a different execution") }
        }
    }

    @Test func anEndedProcessMeetsNoRequirementAndHasNoRunningCode() async throws {
        let ended = RunningCode.process(try await exitedChild())
        let requirement = try ProcessCodeRequirement.allOf { TeamIdentifier("ABCDE12345") }
        expectNoDifference(try ended.satisfies(requirement), false)
        let matches = try await ended.satisfies(requirement, flags: [])
        #expect(!matches)
        await #expect(throws: SecurityError.system(.noSuchProcess)) { try await ended.state() }
    }

    // --- [REQUIREMENTS]

    @Test func aCompiledRequirementSurvivesBothSecurityRepresentations() throws {
        let requirement = try CodeRequirement(#"identifier "com.apple.tool""#)
        expectNoDifference(try CodeRequirement(requirement.data), requirement)
        expectNoDifference(try CodeRequirement(requirement.compiled), requirement)
        #expect(throws: SecurityError.self) { try CodeRequirement(Data()) }
    }

    @Test func everyMachOSliceKeepsItsNativeSelectionAttributes() {
        let processor = CodeSignature.Slice.processor(CPU_TYPE_ARM64, subtype: CPU_SUBTYPE_ARM64_ALL)
        expectNoDifference(processor.attributes[kSecCodeAttributeArchitecture] as? Int32, CPU_TYPE_ARM64)
        expectNoDifference(processor.attributes[kSecCodeAttributeSubarchitecture] as? Int32, CPU_SUBTYPE_ARM64_ALL)
        expectNoDifference(CodeSignature.Slice.offset(4096).attributes[kSecCodeAttributeUniversalFileOffset] as? UInt64, 4096)
        expectNoDifference(CodeSignature.Slice.named("arm64").attributes[kSecCodeAttributeArchitecture] as? String, "arm64")
    }

    @Test func aProgramMeetsTheRequirementItsOwnSignatureStates() async throws {
        let code = try RunningCode.current()
        let signature = try #require(try await code.signature())
        expectNoDifference(try code.signingIdentifier(), signature.identifier)
        expectNoDifference(try code.satisfies(signature.processRequirement), true)
        expectNoDifference(try code.satisfies(ProcessCodeRequirement.allOf { SigningIdentifier(signature.identifier + ".other") }), false)
        try await code.validate(against: signature.designatedRequirement)
        let other = try CodeRequirement("identifier \"\(signature.identifier).other\"")
        let refusal = try await #require(throws: SecurityError.self) { try await code.validate(against: other) }
        expectNoDifference(refusal[case: \.status]?.0, SecurityStatus(errSecCSReqFailed))
    }

    @Test func aRequirementKeepsItsMeaningThroughItsText() throws {
        let requirement = try CodeRequirement("identifier com.example.app and anchor apple generic")
        expectNoDifference(try CodeRequirement(requirement.text), requirement)
        let refusal = try #require(throws: SecurityError.self) { try CodeRequirement("identifier") }
        expectNoDifference(refusal[case: \.status]?.0, SecurityStatus(errSecCSReqInvalid))
    }
}
