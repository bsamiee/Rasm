internal import CasePathsCore
internal import CustomDump
internal import Files
internal import Foundation
internal import System
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct FilePathTests {
    @Test func leavesOutTheExtendedAttributesItsFilterNames() async throws {
        let folder = try TemporaryFolder.current.path
        let (source, copy) = (folder.appending("source"), folder.appending("copy"))
        try Data("text".utf8).write(to: source.url)
        let open = { (path: FilePath) throws in OwnedFileDescriptor(try FileDescriptor.open(path, .readOnly)) }
        try ["user.kept", "user.left"].forEach { name in try open(source).descriptor.setExtendedAttribute(name, to: Data("value".utf8)) }
        try await source.copy(to: copy, options: [.data, .extendedAttributes], ignoringExtendedAttributes: { name in name == "user.left" })
        expectNoDifference(try open(copy).descriptor.extendedAttributeNames().filter { name in name.hasPrefix("user.") }, ["user.kept"])
        expectNoDifference(try String(contentsOf: copy.url, encoding: .utf8), "text")
    }

    @Test(arguments: [FilePath.CopyOptions.clone, .cloneForce]) func refusesAFilterACloneCannotApply(options: FilePath.CopyOptions) async throws {
        let source = try TemporaryFolder.current.path.appending("source")
        let failure = await #expect(throws: FileError.self) { try await source.copy(to: "copy", options: options, ignoringExtendedAttributes: { _ in true }) }
        expectNoDifference(failure?[case: \.system]?.0, .invalidArgument)
    }
}
