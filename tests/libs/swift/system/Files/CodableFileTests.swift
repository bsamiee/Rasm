internal import CasePathsCore
internal import Compression
internal import CustomDump
internal import Encoding
internal import Files
internal import Foundation
internal import System
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct CodableFileTests {
    private let url: URL

    init() throws { url = try TemporaryFolder.current.url.appending(component: "journal.json") }

    @Test func aCommitReturnsTheInstalledRevisionSeparatelyFromItsWarning() throws {
        let file = CodableFile<Int>(url)
        let written = try file.commit(42, replacing: .matching(nil))
        let status = try #require(try url.status())
        expectNoDifference(written.status.revision, status.revision)
        #expect(written.warning == nil)
        #expect(throws: FileError.self) { try file.commit(7, replacing: .matching(nil)) }
        expectNoDifference(try file.read(), 42)
    }

    @Test func compressionWrapsTheCompleteEncodedDocument() throws {
        let file = CodableFile<[Int]>(url, format: .compressed(.json(endsWithNewline: true), using: COMPRESSION_LZFSE))
        try file.write([1, 2])
        let bytes = try NSData(contentsOf: url, options: []).decompressed(using: .lzfse)
        expectNoDifference(bytes, NSData(data: Data("[1,2]\n".utf8)))
        expectNoDifference(try file.read(), [1, 2])
    }

    @Test(arguments: [COMPRESSION_LZ4_RAW, COMPRESSION_LZBITMAP, COMPRESSION_LZMESH, COMPRESSION_LZRAVEN]) func bufferCompressionRestoresTheEntirePropertyList(
        _ algorithm: compression_algorithm
    ) throws {
        let file = CodableFile<[Data]>(url, format: .compressed(.propertyList(), using: algorithm))
        let values = [Data(repeating: 42, count: 65_536)]
        try file.write(values)
        expectNoDifference(try file.read(), values)
    }

    @Test(arguments: [PropertyListSerialization.PropertyListFormat.xml, .binary]) func propertyListsKeepNativeTypesAndTheRequestedFormat(_ format: PropertyListSerialization.PropertyListFormat) throws
    {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = format
        let file = CodableFile<[Date]>(url, format: .propertyList(encoder: encoder))
        let dates = [Date(timeIntervalSinceReferenceDate: 123)]
        try file.write(dates)
        var actual = PropertyListSerialization.PropertyListFormat.openStep
        let decoded = try PropertyListDecoder().decode([Date].self, from: Data(contentsOf: url), format: &actual)
        expectNoDifference(actual, format)
        expectNoDifference(decoded, dates)
        expectNoDifference(try file.read(), dates)
    }

    @Test func readsWhatItWroteUntilItsFileIsRemoved() throws {
        let file = CodableFile<[Int]>(url)
        let absent = try file.read()
        try file.write([1, 2])
        let written = try file.read()
        expectNoDifference(try [url.remove(), url.remove()], [true, false])
        expectNoDifference([absent, written, try file.read()], [nil, [1, 2], nil])
    }

    @Test(arguments: ["", "[1, 2"]) func aTornFileIsAFailureThatNamesIt(contents: String) throws {
        try Data(contents.utf8).write(to: url)
        let failure = #expect(throws: FileError.self) { try CodableFile<[Int]>(url).read() }
        expectNoDifference(failure?[case: \.decoding]?.at, FilePath(url))
    }

    @Test func aDecodingFailureDescribesItsFieldAndNamesItsFile() throws {
        try Data(#"[1, "two"]"#.utf8).write(to: url)
        let failure = #expect(throws: FileError.self) { try CodableFile<[Int]>(url).read() }
        let (cause, description, path) = try (#require(failure?[case: \.decoding]?.0), #require(failure?.errorDescription), url.localPath)
        #expect(cause.fieldDescription.hasPrefix("1 · "))
        #expect(description.contains(cause.fieldDescription))
        #expect(description.contains(path.string))
    }

    @Test func aRevisionAnotherWriterReplacedIsNotWrittenOver() throws {
        let file = CodableFile<[Int]>(url, format: .json(endsWithNewline: true))
        let first = try file.write([1], replacing: .matching(nil))
        let second = try file.write([1, 2], replacing: .matching(first))
        let refusals = [first, nil].map { revision in #expect(throws: FileError.self) { try file.write([3], replacing: .matching(revision)) } }
        expectNoDifference(refusals.map { failure in failure?[case: \.system]?.0 }, [.resourceBusy, .fileExists])
        let read = try #require(try file.snapshot(reusing: ([1], first)))
        expectNoDifference(read.revision, second)
        expectNoDifference(try read.value.get(), [1, 2])
        expectNoDifference(try String(contentsOf: url, encoding: .utf8), "[1,2]\n")
    }

    @Test func malformedContentsKeepTheRevisionNeededForConditionalRepair() throws {
        let file = CodableFile<Int>(url)
        try Data("[".utf8).write(to: url)
        let malformed = try #require(try file.snapshot())
        #expect(malformed.value[case: \.failure]?.is(\.decoding) == true)
        try file.write(5, replacing: .matching(malformed.revision))
        expectNoDifference(try file.read(), 5)
    }

    @Test func theSizeLimitCoversUpdatesIncludingTheFinalNewline() throws {
        let file = CodableFile<Int>(url, format: .json(endsWithNewline: true), maximumBytes: 2)
        try file.write(7)
        let refused = #expect(throws: FileError.self) { try file.update { _ in (10, ()) } }
        expectNoDifference(refused?[case: \.system]?.0, .fileTooLarge)
        expectNoDifference(try file.read(), 7)
    }

    @Test func anUpdateIsMadeAgainOverWhatAnotherWriterLeft() throws {
        let file = CodableFile<[Int]>(url)
        var others = [[1]]
        let updated = try file.update { current in
            try exchange(&others, with: []).forEach { value in try file.write(value) }
            return ((current ?? []) + [2], current)
        }
        expectNoDifference(updated.output, [1])
        expectNoDifference(try file.read(), [1, 2])
    }

    @Test func aStoredNullIsAValue() throws {
        try Data("null".utf8).write(to: url)
        #expect(try CodableFile<Int?>(url).read() == .some(nil))
    }

    @Test func refusesAFolderAndAURLThatNamesNoFile() throws {
        let directory = url.deletingLastPathComponent()
        let folder = #expect(throws: FileError.self) { try CodableFile<Int>(directory).read() }
        expectNoDifference(folder?[case: \.system]?.0, .isDirectory)
        expectNoDifference(folder?[case: \.system]?.at, FilePath(directory))
        let remote = try #require(URL(string: "https://example.invalid/status.json"))
        let failure = #expect(throws: FileError.self) { try CodableFile<Int>(remote).read() }
        expectNoDifference(failure?[case: \.invalidPath], remote)
    }

    @Test func aFileWithNoReadPermissionIsNeitherMissingNorMalformed() throws {
        let path = try url.localPath
        try Data("4".utf8).write(to: url)
        try path.setPermissions([])
        defer { #expect(throws: Never.self) { try path.setPermissions(.ownerReadWrite) } }
        let failure = #expect(throws: FileError.self) { try CodableFile<Int>(url).read() }
        expectNoDifference(failure?[case: \.system]?.0, .permissionDenied)
        expectNoDifference(failure?[case: \.system]?.at, path)
    }

    @Test func usesBothSuppliedCoders() throws {
        let (encoder, decoder) = (JSONEncoder(), JSONDecoder())
        encoder.dateEncodingStrategy = .secondsSince1970
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let file = CodableFile<Date>(url, format: .json(encoder: encoder, decoder: decoder))
        try file.write(Date(timeIntervalSince1970: 7_000))
        expectNoDifference(try String(contentsOf: url, encoding: .utf8), "7000")
        expectNoDifference(try file.read(), Date(timeIntervalSince1970: 7))
    }
}
