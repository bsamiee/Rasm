import CasePathsCore
import CustomDump
import Foundation
import TestSupport
import Testing

@testable import Applications

// --- [FIXTURES] ------------------------------------------------------------------------

private func sdef(command name: String, code: String) -> Data {
    Data(
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <dictionary title="Fixture">
            <suite name="Standard" code="core">
                <command name="\(name)" code="\(code)"/>
            </suite>
        </dictionary>
        """.utf8)
}

private func emptyApplication(in directory: URL) throws -> Installation {
    let bundle = directory.appending(component: "Missing.app", directoryHint: .isDirectory)
    let contents = bundle.appending(component: "Contents", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
    let info = ["CFBundleIdentifier": "com.rasm.missing", "CFBundleVersion": "100", "CFBundlePackageType": "APPL"]
    try PropertyListEncoder().encode(info).write(to: contents.appending(component: "Info.plist"))
    return try Installation(at: bundle)
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryDirectory) struct DictionaryCacheTests {
    @Test func cachesStaticDefinitionsAndInvalidatesWhenModificationDateAdvances() async throws {
        let directory = try #require(TemporaryDirectory.current)
        let installation = try emptyApplication(in: directory)
        let file = directory.appending(component: "app.sdef")
        let initialDate = Date(timeIntervalSince1970: 1_700_000_000)
        try sdef(command: "alpha", code: "FixtAlpa").write(to: file)
        try FileManager.default.setAttributes([.modificationDate: initialDate], ofItemAtPath: file.path(percentEncoded: false))

        let cache = DictionaryCache()
        let first = try await cache.dictionary(for: installation, fallbackDefinition: file)
        expectNoDifference(first.commands.map(\.name), ["alpha"])

        try sdef(command: "beta", code: "FixtBeta").write(to: file)
        try FileManager.default.setAttributes([.modificationDate: initialDate], ofItemAtPath: file.path(percentEncoded: false))
        let hit = try await cache.dictionary(for: installation, fallbackDefinition: file)
        expectNoDifference(hit.commands.map(\.name), ["alpha"])

        try FileManager.default.setAttributes([.modificationDate: initialDate.addingTimeInterval(2)], ofItemAtPath: file.path(percentEncoded: false))
        let refreshed = try await cache.dictionary(for: installation, fallbackDefinition: file)
        expectNoDifference(refreshed.commands.map(\.name), ["beta"])
    }

    @Test func evictsFailedBundleLoadAndSucceedsOnceFallbackAppears() async throws {
        let directory = try #require(TemporaryDirectory.current)
        let installation = try emptyApplication(in: directory)
        let fallback = directory.appending(component: "fallback.sdef")
        let cache = DictionaryCache()

        let failure = try await #require(throws: ApplicationError.self) { try await cache.dictionary(for: installation, fallbackDefinition: fallback) }
        #expect(failure.reason.is(\.undeclared))

        try sdef(command: "open", code: "aevtodoc").write(to: fallback)
        let loaded = try await cache.dictionary(for: installation, fallbackDefinition: fallback)
        expectNoDifference(loaded.commands.map(\.name), ["open"])
    }
}
