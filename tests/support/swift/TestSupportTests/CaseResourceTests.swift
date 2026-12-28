internal import CustomDump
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
        expectNoDifference(entries.map(\.lastPathComponent), [name])
    }

    @Test func aNestedFolderGoesWithTheBodyThatFails() async throws {
        let outer = try TemporaryFolder.current.url
        let marker = outer.appending(component: "outer")
        try Data([1]).write(to: marker)
        let test = try #require(Test.current)
        await #expect(throws: Refusal.self) {
            try await Scoped<TemporaryFolder>(outer).provideScope(for: test, testCase: Test.Case.current) {
                let inner = try TemporaryFolder.current.url
                #expect(inner != outer)
                try Data([2]).write(to: inner.appending(component: "inner"))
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
}
