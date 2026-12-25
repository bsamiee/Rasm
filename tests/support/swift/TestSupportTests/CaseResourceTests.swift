internal import Foundation
internal import System
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct CaseResourceTests {
    private struct Refusal: Error {}

    @Test(arguments: ["first", "second"]) func eachCaseOwnsItsFolder(name: String) throws {
        let folder = try TemporaryFolder.current.url
        try Data().write(to: folder.appending(component: name))
        let entries = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        #expect(entries.map(\.lastPathComponent) == [name])
    }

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
