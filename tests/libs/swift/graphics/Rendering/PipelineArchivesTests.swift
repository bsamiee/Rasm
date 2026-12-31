internal import CustomDump
internal import Foundation
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private let built = Date(timeIntervalSinceReferenceDate: 1_000)

private func archive(_ index: Int) -> String { "0000000\(index)-0000-4000-8000-000000000000.metallib" }

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct PipelineArchivesTests {
    private let folder: URL

    init() throws {
        folder = try TemporaryFolder.current.url.appending(components: "library", "variant", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    private var names: [String] { get throws { try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).map(\.lastPathComponent).sorted() } }

    private func write(_ name: String, aged seconds: TimeInterval, permissions: Int = 0o600) throws {
        let file = folder.appending(component: name)
        try Data(name.utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: built + seconds, .posixPermissions: permissions], ofItemAtPath: file.path(percentEncoded: false))
    }

    @Test func opensArchivesNewestFirstIncludingTheBuildTimeAndRemovesOnlyStaleOwnedFiles() throws {
        let foreign = [".staging", "notes.txt", "shared.metallib"]
        try foreign.forEach { name in try write(name, aged: -60) }
        try [(0, 0), (1, 60), (2, -60)].forEach { index, seconds in try write(archive(index), aged: seconds) }
        let loaded = PipelineArchives(folder: folder, built: built).load(\.lastPathComponent)
        expectNoDifference(loaded, [archive(1), archive(0)])
        expectNoDifference(try names, [".staging", archive(0), archive(1), "notes.txt", "shared.metallib"])
    }

    @Test func anArchiveThatDoesNotOpenGoesOnlyWhereItCouldBeReadAndHoldsNone() throws {
        try write(archive(0), aged: 0)
        try write(archive(1), aged: 0, permissions: 0)
        let loaded = PipelineArchives(folder: folder, built: built).load { _ -> URL? in nil }
        expectNoDifference(loaded, [])
        expectNoDifference(try names, [archive(1)])
    }

    @Test func aFolderKeepsTheArchiveJustWrittenBesideItsSevenNewest() throws {
        try (0..<10).forEach { index in try write(archive(index), aged: Double(index)) }
        PipelineArchives(folder: folder, built: built).prune(keeping: folder.appending(component: archive(0)))
        expectNoDifference(try names, ([0] + (3..<10)).map(archive))
    }
}
