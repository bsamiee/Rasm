internal import CustomDump
internal import Encoding
internal import Files
internal import Foundation
internal import Testing
internal import TestingSupport

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite(.temporaryDirectory) struct TemporaryDirectoryTests {
    @Test func removingTheScopeAfterBodyFailureAlsoRemovesItsContents() async throws {
        let root = try #require(TemporaryDirectory.current)
        let failure = try await #require(throws: FileError.self) {
            try await root.withTemporaryDirectory(
                prefix: "sandbox", failing: { $0 }, combine: FileError.combined,
                { folder throws(FileError) in
                    #expect(folder.deletingLastPathComponent() == root)
                    let record = folder.appending(component: "payload")
                    try FileError.catching { try Data([42]).write(to: record) }
                    throw FileError(.invalidPath(record))
                })
        }
        switch failure.reason {
        case .invalidPath(let record):
            expectNoDifference(record.lastPathComponent, "payload")
            #expect(!FileManager.default.fileExists(atPath: record.path(percentEncoded: false)))
        default: Issue.record("Expected the body failure, got \(failure)")
        }
        let remaining = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        #expect(remaining.isEmpty)
    }
}
