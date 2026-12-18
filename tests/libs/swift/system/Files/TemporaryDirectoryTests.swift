internal import CustomDump
internal import Encoding
internal import Files
internal import Foundation
internal import TestSupport
internal import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite(.temporaryDirectory) struct TemporaryDirectoryTests {
    @Test(arguments: [Data([0x28]), Data([0xD1])]) func eachCaseOwnsItsDirectoryAndPassesItToChildTasks(_ payload: Data) async throws {
        let directory = try #require(TemporaryDirectory.current)
        let name = "payload"
        try payload.write(to: directory.appending(component: name), options: .withoutOverwriting)

        async let loaded = { () throws -> Data in
            let directory = try #require(TemporaryDirectory.current)
            return try Data(contentsOf: directory.appending(component: name))
        }()
        let childPayload = try await loaded
        expectNoDifference(childPayload, payload)
    }

    @Test func anAlreadyCancelledCaseDoesNotEnterItsDirectoryScope() async throws {
        let test = try #require(Test.current)
        let testCase = Test.Case.current
        await withTaskGroup(of: Void.self) { group in
            group.cancelAll()
            group.addTask {
                await #expect(throws: CancellationError.self) {
                    try await TemporaryDirectory.temporaryDirectory.provideScope(for: test, testCase: testCase) {
                        Issue.record("The cancelled case entered its directory scope")
                    }
                }
            }
        }
    }

    @Test func cancellationRemovesTheInnerDirectoryAndRestoresTheOuterScope() async throws {
        let outer = try #require(TemporaryDirectory.current)
        let test = try #require(Test.current)
        let testCase = Test.Case.current
        let ready = AsyncStream<URL>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let parked = AsyncStream<Void>.makeStream()
        let work = Task {
            defer {
                #expect(TemporaryDirectory.current == outer)
                ready.continuation.finish()
            }
            try await TemporaryDirectory.temporaryDirectory.provideScope(for: test, testCase: testCase) {
                let inner = try #require(TemporaryDirectory.current)
                #expect(inner != outer)
                try Data([42]).write(to: inner.appending(component: "payload"))
                ready.continuation.yield(inner)
                _ = await parked.stream.first { _ in true }
                try Task.checkCancellation()
            }
        }
        let inner = await ready.stream.first { _ in true }
        work.cancel()
        parked.continuation.finish()
        _ = try await #require(throws: CancellationError.self) { try await work.value }
        let folder = try #require(inner)
        #expect(!FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: outer.path(percentEncoded: false)))
    }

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
