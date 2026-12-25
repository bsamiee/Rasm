internal import CasePathsCore
internal import CustomDump
internal import Files
internal import Foundation
internal import System
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private struct WorkError: Error, Equatable {}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct URLTests {
    @Test(arguments: [0o400, 0o600, 0o666], [URL.Durability.atomic, .ordered, .persisted, .persistedWithDirectory]) func aReplacementTakesItsPermissionsWhateverTheUmask(
        mode: CInterop.Mode, durability: URL.Durability
    ) throws {
        let file = try TemporaryFolder.current.url.appending(components: "nested", "record")
        try ["old", "new"].forEach { text in try file.writeAtomically(Data(text.utf8), permissions: FilePermissions(rawValue: mode), durability: durability) }
        expectNoDifference(try String(contentsOf: file, encoding: .utf8), "new")
        #expect(try file.filePath.stat().permissions == FilePermissions(rawValue: mode))
    }

    @Test(arguments: ["settings/record", "settings/absent/record", "chained"]) func aReplacementOfALinkWritesTheFileItNames(destination: String) throws {
        let folder = try TemporaryFolder.current.url
        let (link, chained) = (folder.appending(component: "link"), folder.appending(component: "chained"))
        let target = folder.appending(path: destination == "chained" ? "settings/record" : destination)
        try FileManager.default.createDirectory(at: folder.appending(component: "settings"), withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: chained.path(percentEncoded: false), withDestinationPath: "settings/record")
        try FileManager.default.createSymbolicLink(atPath: link.path(percentEncoded: false), withDestinationPath: destination)
        try ["old", "new"].forEach { text in try link.writeAtomically(Data(text.utf8)) }
        expectNoDifference(try String(contentsOf: target, encoding: .utf8), "new")
        expectNoDifference(try FileManager.default.destinationOfSymbolicLink(atPath: link.path(percentEncoded: false)), destination)
        expectNoDifference(try FileManager.default.contentsOfDirectory(at: target.deletingLastPathComponent(), includingPropertiesForKeys: nil).map(\.lastPathComponent), ["record"])
    }

    @Test func aLinkThatNamesItselfIsRefused() throws {
        let link = try TemporaryFolder.current.url.appending(component: "link")
        try FileManager.default.createSymbolicLink(atPath: link.path(percentEncoded: false), withDestinationPath: "link")
        let failure = #expect(throws: FileError.self) { try link.writeAtomically(Data()) }
        expectNoDifference(failure?[case: \.system]?.0, .tooManySymbolicLinkLevels)
    }

    @Test func aFailedReplacementLeavesWhatItWouldReplaceAndNothingBeside() throws {
        let folder = try TemporaryFolder.current.url
        let occupied = folder.appending(component: "record")
        try FileManager.default.createDirectory(at: occupied, withIntermediateDirectories: false)
        try Data("kept".utf8).write(to: occupied.appending(component: "inside"))
        let failure = #expect(throws: FileError.self) { try occupied.writeAtomically(Data("new".utf8)) }
        expectNoDifference(failure?[case: \.system].map { code, path in [code.description, path?.string] }, [Errno.isDirectory.description, occupied.filePath.string])
        expectNoDifference(try FileManager.default.subpathsOfDirectory(atPath: folder.path(percentEncoded: false)).sorted(), ["record", "record/inside"])
    }

    @Test func aTemporaryDirectoryGoesWithItsContentsAfterAFailure() async throws {
        let root = try TemporaryFolder.current.url
        let (outcome, removed) = try await root.withTemporaryDirectory(prefix: "sandbox") { folder async throws(WorkError) in
            #expect(folder.lastPathComponent.hasPrefix("sandbox-"))
            #expect(FileManager.default.createFile(atPath: folder.appending(component: "payload").path(percentEncoded: false), contents: Data([42])))
            throw WorkError()
        }
        expectNoDifference(outcome.map { _ in 0 }, .failure(WorkError()))
        #expect(removed == nil)
        #expect(try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) == [])
    }
}
