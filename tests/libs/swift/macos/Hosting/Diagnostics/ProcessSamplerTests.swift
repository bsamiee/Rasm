internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Processes
internal import TestSupport
internal import Testing

@testable internal import Hosting

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryDirectory) struct ProcessSamplerTests {
    let folder: URL
    let process: ProcessInstance

    init() throws {
        folder = try #require(TemporaryDirectory.current)
        process = try #require(ProcessInstance(rawValue: "42@123456"))
    }

    @Test func samplesReturnsEmptyWhenDirectoryDoesNotExist() throws {
        let missing = folder.appending(component: "nonexistent", directoryHint: .isDirectory)
        expectNoDifference(try ProcessSampler.samples(of: process, in: missing), [])
    }

    @Test func samplesOrdersNewestFirstAndFiltersByEarliestModificationDate() throws {
        let older = folder.appending(component: "older.sample.txt")
        let newer = folder.appending(component: "newer.sample.txt")
        let unrelated = folder.appending(component: "trace.txt")
        let log = folder.appending(component: "custom.log")
        try Data("old".utf8).write(to: older)
        try Data("new".utf8).write(to: newer)
        try Data().write(to: unrelated)
        try Data().write(to: log)
        try FileManager.default.createDirectory(at: folder.appending(component: "directory.sample.txt"), withIntermediateDirectories: true)
        let newDate = Date.testEpoch
        try FileManager.default.setAttributes([.modificationDate: newDate.addingTimeInterval(-60)], ofItemAtPath: older.path(percentEncoded: false))
        try FileManager.default.setAttributes([.modificationDate: newDate], ofItemAtPath: newer.path(percentEncoded: false))

        let all = try ProcessSampler.samples(of: process, in: folder)
        expectNoDifference(all.map(\.lastPathComponent), ["newer.sample.txt", "older.sample.txt"])

        let recent = try ProcessSampler.samples(of: process, since: newDate, in: folder)
        expectNoDifference(recent.map(\.lastPathComponent), ["newer.sample.txt"])
        let custom = try ProcessSampler.samples(of: process, in: folder, configuration: .init(fileExtension: "log"))
        expectNoDifference(custom.map(\.lastPathComponent), [log.lastPathComponent])
    }
}
