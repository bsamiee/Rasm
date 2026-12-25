import Concurrency
import CustomDump
internal import Encoding
import Foundation
import LightweightCodeRequirements
import Processes
import Security
import Subprocess
import System
import TestSupport
import Testing

@testable import Applications

// --- [FIXTURES] ------------------------------------------------------------------------

private let (missing, ended) = (FilePath("/nonexistent/tool"), ProcessInstance(rawValue: "1@0"))

private let calls: [(name: String, call: @Sendable () async throws -> Void)] = [
    ("reading a file", { _ = try await CodeSignature(of: missing) }), ("validating a file", { try await CodeSignature.validate(missing) }),
    ("reading a process", { _ = try await ended?.codeSignature() }), ("validating a process", { _ = try await ended?.validateCode() })
]

private let (earlier, later) = (Date(timeIntervalSince1970: 1_700_000_000), Date(timeIntervalSince1970: 1_800_000_000))

private let dates: [(fields: [String: any Sendable], signed: CodeSignature.SigningDate?)] = [
    ([kSecCodeInfoTimestamp as String: later, kSecCodeInfoTime as String: earlier], .certified(later)), ([kSecCodeInfoTime as String: earlier], .stated(earlier)), ([:], nil)
]

private let periods: [(start: Date?, end: Date?, validity: Range<Date>?)] = [(earlier, later, earlier..<later), (later, earlier, nil), (nil, later, nil), (earlier, nil, nil)]

private func resigned(_ tool: FilePath, as identifier: String) async throws -> FilePath {
    let copy = try TemporaryFolder.current.path.appending("impostor")
    try FileManager.default.copyItem(atPath: tool.string, toPath: copy.string)
    let signing = try await run(.path("/usr/bin/codesign"), arguments: ["--force", "--sign", "-", "--identifier", identifier, copy.string], output: .discarded, error: .string(limit: 4096))
    try #require(signing.terminationStatus.isSuccess, "\(signing.standardError)")
    return copy
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct CodeSignatureTests {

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

    @Test func tellsApplesOwnCodeFromCodeThatStatesItsIdentifier() async throws {
        let tool = try #require(try await CodeSignature(of: "/bin/ls"))
        let impostor = try #require(try await CodeSignature(of: resigned("/bin/ls", as: "com.apple.ls")))
        expectNoDifference([tool.identifier, impostor.identifier], ["com.apple.ls", "com.apple.ls"])
        expectNoDifference([tool.isApple, impostor.isApple], [true, false])
        #expect(tool.signed != nil && impostor.signed == nil)
    }

    @Test func onlyAFileThatIsThereReadsAsUnsigned() async throws {
        let unsigned = try TemporaryFolder.current.path.appending("notes.txt")
        try Data("notes".utf8).write(to: URL(filePath: unsigned.string))
        #expect(try await CodeSignature(of: unsigned) == nil)
        await #expect(throws: ApplicationError.security(SecurityStatus(errSecCSStaticCodeNotFound), nil)) { try await CodeSignature(of: missing) }
    }

    @Test func anUnsignedFileIsNotValidCode() async throws {
        let unsigned = try TemporaryFolder.current.path.appending("notes.txt")
        try Data("notes".utf8).write(to: URL(filePath: unsigned.string))
        let refusal = await #expect(throws: ApplicationError.self) { try await CodeSignature.validate(unsigned) }
        let cause: NSError? =
            switch refusal {
            case .security(SecurityStatus(errSecCSUnsigned), let cause)?: cause
            default: nil
            }
        expectNoDifference(cause.map { cause in NSError(domain: cause.domain, code: cause.code) }, NSError(domain: NSOSStatusErrorDomain, code: Int(errSecCSUnsigned)))
    }

    // --- [FIELDS]

    @Test(arguments: dates) func prefersTheDateATimestampAuthorityCertified(fields: [String: any Sendable], signed: CodeSignature.SigningDate?) throws {
        let required: [String: any Sendable] = [
            kSecCodeInfoIdentifier as String: "com.example.tool", kSecCodeInfoFlags as String: UInt32(0), kSecCodeInfoCdHashes as String: [Data([1])], kSecCodeInfoUnique as String: Data([1])
        ]
        let signature = try #require(try CodeSignature(required.merging(fields) { value, _ in value }, location: URL(filePath: "/tmp/tool"), designatedRequirement: nil, isApple: false))
        expectNoDifference(signature.signed, signed)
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
        let nested = { (levels: Int) in (0..<levels).reduce([String: Any]()) { inner, _ in ["inner": inner] } }
        expectNoDifference(Array(try CodeSignature.Entitlements(nested(128)).values.keys), ["inner"])
        #expect(throws: ApplicationError.invalidData) { try CodeSignature.Entitlements(nested(129)) }
    }
}

struct RunningCodeTests {
    @Test func readsTheStatusTheKernelKeepsForAProcess() async throws {
        let sleeping = try ProcessInstance.spawn(executable: "/bin/sleep", arguments: ["60"]).process
        defer { kill(sleeping.pid, SIGKILL) }
        let code = try await sleeping.runningCode()
        expectNoDifference(code.identifier, "com.apple.sleep")
        #expect(code.status.isSuperset(of: [.valid, .platform]))
        #expect(try await sleeping.runsInstalledCode())
    }

    @Test func aProcessThatEndedSatisfiesNothing() async throws {
        let (ended, exit) = try ProcessInstance.spawn(executable: "/usr/bin/true")
        _ = await exit.outcome()
        #expect(try !ended.satisfies(ProcessCodeRequirement.allOf { TeamIdentifier("ABCDE12345") }))
    }
}
