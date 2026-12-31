internal import CasePathsCore
internal import CustomDump
internal import Files
internal import Fixtures
internal import Foundation
internal import System
internal import TestSupport
internal import Testing

@testable internal import Processes

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct ProcessSampleTests {
    @Test func listsSamplesNewestFirstSinceADate() throws {
        let folder = try TemporaryFolder.current.url
        let process = try #require(ProcessInstance(rawValue: "42@123456"))
        try [("older.sample.txt", -60.0), ("newer.sample.txt", 0), ("trace.txt", 0)].forEach { name, offset in
            let file = folder.appending(component: name)
            try Data().write(to: file)
            try FileManager.default.setAttributes([.modificationDate: Date.testEpoch.addingTimeInterval(offset)], ofItemAtPath: file.path(percentEncoded: false))
        }
        try FileManager.default.createDirectory(at: folder.appending(component: "directory.sample.txt"), withIntermediateDirectories: false)
        expectNoDifference(try process.samples(in: folder).map(\.lastPathComponent), ["newer.sample.txt", "older.sample.txt"])
        expectNoDifference(try process.samples(since: .testEpoch, in: folder).map(\.lastPathComponent), ["newer.sample.txt"])
        expectNoDifference(try process.samples(in: folder.appending(component: "absent")), [])
    }

    @Test func refusesTheNextOwnerOfItsNumberBeforeCreatingAFolder() async throws {
        let folder = try TemporaryFolder.current.url.appending(component: "samples")
        let current = try ProcessInstance.current()
        let earlier = ProcessInstance(pid: current.pid, started: current.started - 1)
        let failure = await #expect(throws: ProcessError.self) { try await earlier.sample(in: folder) }
        expectNoDifference(failure?[case: \.system], .noSuchProcess)
        #expect(try folder.status() == nil)
    }
}
