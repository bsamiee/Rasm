internal import CustomDump
internal import Files
internal import Foundation
internal import System
internal import Testing

@testable internal import TestSupport

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct CaseResourceTests {

    // --- [FOLDERS]

    @Test(arguments: ["first", "second"]) func eachCaseOwnsItsFolder(name: String) throws {
        let folder = try TemporaryFolder.current.url
        try Data().write(to: folder.appending(component: name))
        let entries = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        expectNoDifference(entries.map(\.lastPathComponent), [name])
    }

    @Test func aNestedFolderGoesWithTheBodyThatFails() async throws {
        let outer = try TemporaryFolder.current.url
        let marker = outer.appending(component: "outer")
        try Data([1]).write(to: marker)
        let test = try #require(Test.current)
        await #expect(throws: Refusal()) {
            try await Scoped<TemporaryFolder>(outer).provideScope(for: test, testCase: Test.Case.current) {
                let inner = try TemporaryFolder.current.url
                #expect(inner != outer)
                let directory = inner.appending(component: "inner", directoryHint: .isDirectory)
                try directory.createDirectory()
                try Data([2]).write(to: directory.appending(component: "locked"))
                try directory.localPath.setPermissions(.ownerReadExecute)
                throw Refusal()
            }
        }
        #expect(try TemporaryFolder.current.url == outer)
        #expect(try Data(contentsOf: marker) == Data([1]))
        let entries = try FileManager.default.contentsOfDirectory(at: outer, includingPropertiesForKeys: nil)
        expectNoDifference(entries.map(\.lastPathComponent), [marker.lastPathComponent])
    }

    @Test(.socketFolder) func aSocketPathHoldsANameOfSixtyBytes() throws {
        let path = try TemporaryFolder.current.path.appending(String(repeating: "s", count: 60))
        #expect(path.string.utf8.count < 104)
    }

    // --- [FILE_ARRIVAL]

    @Test func registrationFindsAPreexistingFileWithoutReadingItsContents() async throws {
        let file = try TemporaryFolder.current.url.appending(component: "ready")
        try Data().write(to: file)
        try file.localPath.setPermissions([])
        try await TemporaryFolder.waitForFile(at: file)
    }

    @Test func aRegisteredWatchWaitsPastAnUnrelatedWrite() async throws {
        let folder = try TemporaryFolder.current
        let file = folder.url.appending(component: "ready")
        let unrelated = folder.url.appending(component: "log")
        let directory = try FileDescriptor.open(folder.path, .readOnly, options: [.directory, .closeOnExec])
        let watch = OwnedFileDescriptor(directory).watch(.written)
        defer { await watch.end() }
        let changes = watch.changes.map { change in
            let write: () throws -> Void =
                change.isEmpty
                ? { try Data().write(to: unrelated, options: .withoutOverwriting) }
                : {
                    try #require(change.contains(.written))
                    try Data([7]).write(to: file, options: .withoutOverwriting)
                }
            try write()
        }
        try await TemporaryFolder.waitForFile(at: file, changes: changes)
        #expect(try Data(contentsOf: unrelated).isEmpty)
        #expect(try Data(contentsOf: file) == Data([7]))
    }

    @Test func aClosedWatchDoesNotReportAMissingFileAsPresent() async throws {
        let folder = try TemporaryFolder.current
        let file = folder.url.appending(component: "missing")
        let directory = try FileDescriptor.open(folder.path, .readOnly, options: [.directory, .closeOnExec])
        let watch = OwnedFileDescriptor(directory).watch(.written)
        await watch.end()
        await #expect(throws: Errno.noSuchFileOrDirectory) { try await TemporaryFolder.waitForFile(at: file, changes: watch.changes) }
    }

    @Test func aCancelledWatchReportsCancellation() async throws {
        let file = try TemporaryFolder.current.url.appending(component: "missing")
        let missing = Task.immediate { try await TemporaryFolder.waitForFile(at: file) }
        missing.cancel()
        await #expect(throws: CancellationError.self) { try await missing.value }
    }
}
