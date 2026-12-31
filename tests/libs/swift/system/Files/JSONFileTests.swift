internal import CasePathsCore
internal import CustomDump
internal import Files
internal import Foundation
internal import System
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct JSONFileTests {
    private let url: URL

    init() throws { url = try TemporaryFolder.current.url.appending(component: "journal.json") }

    @Test func readsWhatItWroteUntilItsFileIsRemoved() throws {
        let file = JSONFile<[Int]>(url)
        let absent = try file.read()
        try file.write([1, 2])
        let written = try file.read()
        expectNoDifference(try [file.remove(), file.remove()], [true, false])
        expectNoDifference([absent, written, try file.read()], [nil, [1, 2], nil])
    }

    @Test(arguments: ["", "[1, 2"]) func aTornFileIsAFailureThatNamesIt(contents: String) throws {
        try Data(contents.utf8).write(to: url)
        let failure = #expect(throws: FileError.self) { try JSONFile<[Int]>(url).read() }
        expectNoDifference(failure?[case: \.decoding]?.at, FilePath(url))
    }

    @Test func aStoredNullIsAValue() throws {
        try Data("null".utf8).write(to: url)
        #expect(try JSONFile<Int?>(url).read() == .some(nil))
    }

    @Test func refusesAFolderAndAURLThatNamesNoFile() throws {
        let directory = url.deletingLastPathComponent()
        let folder = #expect(throws: FileError.self) { try JSONFile<Int>(directory).read() }
        expectNoDifference(folder?[case: \.cocoa]?.filePath.map { path in FilePath(path) }, FilePath(directory))
        let remote = try #require(URL(string: "https://example.invalid/status.json"))
        let failure = #expect(throws: FileError.self) { try JSONFile<Int>(remote).read() }
        expectNoDifference(failure?[case: \.invalidPath], remote)
    }

    @Test func aFileWithNoReadPermissionIsNeitherMissingNorMalformed() throws {
        let path = url.path(percentEncoded: false)
        try Data("4".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        defer { #expect(throws: Never.self) { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path) } }
        let failure = #expect(throws: FileError.self) { try JSONFile<Int>(url).read() }
        let cause = try #require(failure?[case: \.cocoa])
        expectNoDifference(cause.code, .fileReadNoPermission)
        expectNoDifference(cause.filePath, path)
    }

    @Test func usesBothSuppliedCoders() throws {
        let (encoder, decoder) = (JSONEncoder(), JSONDecoder())
        encoder.dateEncodingStrategy = .secondsSince1970
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let file = JSONFile<Date>(url, encoder: encoder, decoder: decoder)
        try file.write(Date(timeIntervalSince1970: 7_000))
        expectNoDifference(try String(contentsOf: url, encoding: .utf8), "7000")
        expectNoDifference(try file.read(), Date(timeIntervalSince1970: 7))
    }
}
