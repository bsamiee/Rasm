internal import CustomDump
internal import Foundation
internal import Synchronization
internal import System
internal import TestSupport
internal import Testing

// --- [TYPES] ---------------------------------------------------------------------------

private struct SharedVisit: CaseResource {
    static let isSharedByCases = true
    private static let visits = Atomic(0)

    let number: Int

    static func provide(_: Void, to body: @Sendable (Self) async throws -> Void) async throws { try await body(Self(number: visits.add(1, ordering: .relaxed).newValue)) }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct CaseResourceTests {
    private struct Refusal: Error {}

    @Test(arguments: ["first", "second"]) func eachCaseOwnsItsFolder(name: String) throws {
        let folder = try TemporaryFolder.current.url
        try Data().write(to: folder.appending(component: name))
        let entries = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        expectNoDifference(entries.map(\.lastPathComponent), [name])
    }

    @Test(Scoped<SharedVisit>(()), arguments: [1, 2]) func casesOfOneTestReadOneSharedResource(_: Int) throws { #expect(try SharedVisit.current.number == 1) }

    @Test func aFolderGoesWithTheBodyThatFails() async throws {
        let (folders, provided) = AsyncStream<URL>.makeStream()
        await #expect(throws: Refusal.self) {
            try await TemporaryFolder.provide(.temporaryDirectory) { folder in
                try Data().write(to: folder.url.appending(component: "left"))
                provided.yield(folder.url)
                throw Refusal()
            }
        }
        let folder = try #require(await folders.first { _ in true })
        #expect(throws: CocoaError.self) { try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) }
    }

    @Test(.socketFolder) func aSocketPathHoldsANameOfSixtyBytes() throws {
        let path = try TemporaryFolder.current.path.appending(String(repeating: "s", count: 60))
        #expect(path.string.utf8.count < 104)
    }
}
