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
    @Test func sampleArgumentsRoundDurationUpAndIntervalDownBeforeStaging() throws {
        let process = try #require(ProcessInstance(rawValue: "42@123456"))
        let duration = Duration(secondsComponent: 1, attosecondsComponent: 1)
        expectNoDifference(try process.sampleArguments(for: duration, every: .microseconds(1900), fullPaths: true), ["42", "2", "1", "-mayDie", "-fullPaths"])
        let tooLong = Int64(Int32.max) + 1
        let failure = #expect(throws: ProcessError.self) { try process.sampleArguments(for: .seconds(tooLong), every: .zero, fullPaths: false) }
        expectNoDifference(failure?[case: \.system], .overflow)
        let interval = #expect(throws: ProcessError.self) { try process.sampleArguments(for: .zero, every: .milliseconds(tooLong), fullPaths: false) }
        expectNoDifference(interval?[case: \.system], .overflow)
    }

    @Test func listsSamplesNewestFirstSinceADate() throws {
        let folder = try TemporaryFolder.current.url
        let process = try #require(ProcessInstance(rawValue: "42@123456"))
        try [("older.sample.txt", -60.0), ("newer.sample.txt", 0), ("trace.txt", 0)].forEach { name, offset in
            var file = folder.appending(component: name)
            try Data().write(to: file)
            var attributes = URLResourceValues()
            attributes.contentModificationDate = Date.testEpoch.addingTimeInterval(offset)
            try file.setResourceValues(attributes)
        }
        try FileManager.default.createDirectory(at: folder.appending(component: "directory.sample.txt"), withIntermediateDirectories: false)
        expectNoDifference(try process.samples(in: folder).map(\.lastPathComponent), ["newer.sample.txt", "older.sample.txt"])
        let listed = ["older.sample.txt", "gone.sample.txt", "newer.sample.txt"].map { folder.appending(component: $0) }
        expectNoDifference(try ProcessInstance.samples(since: .distantPast, in: folder, among: listed).map(\.lastPathComponent), ["newer.sample.txt", "older.sample.txt"])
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
