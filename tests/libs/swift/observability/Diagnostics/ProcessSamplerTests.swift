internal import CustomDump
internal import Errors
internal import Foundation
internal import Processes
internal import System
internal import Testing

@testable internal import Diagnostics

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1)))
final class ProcessSamplerTests {
    let folder = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString).resolvingSymlinksInPath()

    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }

    deinit {
        do { try FileManager.default.removeItem(at: folder) } catch { Issue.record(error) }
    }

    @Test
    func samplesReturnsEmptyWhenDirectoryDoesNotExist() throws {
        let missing = folder.appending(component: "nonexistent", directoryHint: .isDirectory)
        let current = try ProcessInstance.current()
        expectNoDifference(try ProcessSampler.samples(of: current, since: .distantPast, in: missing), [])
    }

    @Test
    func samplesOrdersNewestFirstAndFiltersByEarliestModificationDate() throws {
        let current = try ProcessInstance.current()
        let older = folder.appending(component: "older.sample.txt")
        let newer = folder.appending(component: "newer.sample.txt")
        try Data("old".utf8).write(to: older)
        try Data("new".utf8).write(to: newer)
        let oldDate = Date(timeIntervalSince1970: 1_700_000_000)
        let midDate = Date(timeIntervalSince1970: 1_700_000_050)
        let newDate = Date(timeIntervalSince1970: 1_700_000_100)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: older.path(percentEncoded: false))
        try FileManager.default.setAttributes([.modificationDate: newDate], ofItemAtPath: newer.path(percentEncoded: false))

        let all = try ProcessSampler.samples(of: current, since: .distantPast, in: folder)
        expectNoDifference(all.map(\.lastPathComponent), ["newer.sample.txt", "older.sample.txt"])

        let recent = try ProcessSampler.samples(of: current, since: midDate, in: folder)
        expectNoDifference(recent.map(\.lastPathComponent), ["newer.sample.txt"])
    }

    @Test
    func sampleOnMissingProcessThrowsNoSuchProcessDiagnosticError() async throws {
        let missing = try #require(ProcessInstance(rawValue: "\(pid_t.max)@1"))
        let error = await #expect(throws: DomainError<DiagnosticReason>.self) {
            try await ProcessSampler.sample(missing, for: .seconds(1), in: folder)
        }
        expectNoDifference(error?.reason, DiagnosticReason.system(.noSuchProcess))
    }
}
