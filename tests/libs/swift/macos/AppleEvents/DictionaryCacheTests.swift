import CasePathsCore
import CustomDump
import Errors
import Foundation
import Testing

@testable import AppleEvents

// --- [OPERATIONS] ----------------------------------------------------------------------

private func sdef(command name: String, code: String) -> Data {
    Data(
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <dictionary title="Fixture">
            <suite name="Standard" code="core">
                <command name="\(name)" code="\(code)"/>
            </suite>
        </dictionary>
        """.utf8
    )
}

private func withTemporaryDirectory(_ body: (URL) async throws -> Void) async throws {
    let directory = FileManager.default.temporaryDirectory.appending(component: "sdef-cache-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { do { try FileManager.default.removeItem(at: directory) } catch { Issue.record(error) } }
    try await body(directory)
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite
struct DictionaryCacheTests {
    @Test
    func cachesStaticFilesAndInvalidatesWhenModificationDateAdvances() async throws {
        try await withTemporaryDirectory { directory in
            let file = directory.appending(component: "app.sdef")
            let initialDate = Date(timeIntervalSince1970: 1_700_000_000)
            try sdef(command: "alpha", code: "FixtAlpa").write(to: file)
            try FileManager.default.setAttributes([.modificationDate: initialDate], ofItemAtPath: file.path(percentEncoded: false))

            let cache = DictionaryCache()
            let first = try await cache.dictionary(at: file)
            expectNoDifference(first.commands.map(\.name), ["alpha"])

            try sdef(command: "beta", code: "FixtBeta").write(to: file)
            try FileManager.default.setAttributes([.modificationDate: initialDate], ofItemAtPath: file.path(percentEncoded: false))
            let hit = try await cache.dictionary(at: file)
            expectNoDifference(hit.commands.map(\.name), ["alpha"])

            try FileManager.default.setAttributes([.modificationDate: initialDate.addingTimeInterval(2)], ofItemAtPath: file.path(percentEncoded: false))
            let refreshed = try await cache.dictionary(at: file)
            expectNoDifference(refreshed.commands.map(\.name), ["beta"])
        }
    }

    @Test
    func evictsFailedBundleLoadAndSucceedsOnceFallbackAppears() async throws {
        try await withTemporaryDirectory { directory in
            let bundle = directory.appending(component: "Missing.app", directoryHint: .isDirectory)
            let fallback = directory.appending(component: "fallback.sdef")
            let descriptor = DictionaryCache.Descriptor(url: bundle, identifier: "com.rasm.missing", build: "100")
            let cache = DictionaryCache()

            let failure = try await #require(throws: DomainError<AppleEventReason>.self) {
                try await cache.dictionary(for: descriptor, fallbackDefinition: fallback)
            }
            #expect(failure.reason.is(\.undeclared))

            try sdef(command: "open", code: "aevtodoc").write(to: fallback)
            let loaded = try await cache.dictionary(for: descriptor, fallbackDefinition: fallback)
            expectNoDifference(loaded.commands.map(\.name), ["open"])
        }
    }
}
