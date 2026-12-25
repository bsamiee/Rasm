internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Processes
internal import TestSupport
internal import Testing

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
}
