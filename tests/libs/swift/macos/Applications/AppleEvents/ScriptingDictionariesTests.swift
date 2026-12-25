import CasePathsCore
import CoreServices.AE
import CustomDump
internal import Encoding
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

private func emptyApplication(in directory: URL, stating extra: [String: String] = [:]) throws -> Installation {
    let bundle = directory.appending(component: "Missing.app", directoryHint: .isDirectory)
    let contents = bundle.appending(component: "Contents", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
    let info = ["CFBundleIdentifier": "com.rasm.missing", "CFBundleVersion": "100", "CFBundlePackageType": "APPL"]
    try PropertyListEncoder().encode(info.merging(extra) { _, stated in stated }).write(to: contents.appending(component: "Info.plist"))
    return try Installation(at: bundle)
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct ScriptingDictionariesTests {
    @Test func cachesStaticDefinitionsAndInvalidatesWhenModificationDateAdvances() async throws {
        let directory = try TemporaryFolder.current.url
        let installation = try emptyApplication(in: directory)
        let file = directory.appending(component: "app.sdef")
        let initialDate = Date(timeIntervalSince1970: 1_700_000_000)
        try sdef(command: "alpha", code: "FixtAlpa").write(to: file)
        try FileManager.default.setAttributes([.modificationDate: initialDate], ofItemAtPath: file.path(percentEncoded: false))

        let cache = ScriptingDictionaries(.init(cacheDirectory: nil, fallbackDefinition: { _ in file }), capacity: 1)
        let first = try await cache.dictionary(of: installation)
        expectNoDifference(first.commands.map(\.name), ["alpha"])

        try sdef(command: "beta", code: "FixtBeta").write(to: file)
        try FileManager.default.setAttributes([.modificationDate: initialDate], ofItemAtPath: file.path(percentEncoded: false))
        let hit = try await cache.dictionary(of: installation)
        expectNoDifference(hit.commands.map(\.name), ["alpha"])

        try FileManager.default.setAttributes([.modificationDate: initialDate.addingTimeInterval(2)], ofItemAtPath: file.path(percentEncoded: false))
        let refreshed = try await cache.dictionary(of: installation)
        expectNoDifference(refreshed.commands.map(\.name), ["beta"])
    }

    @Test func readsAGrowingDictionaryAgainWhereverItWasFound() async throws {
        let directory = try TemporaryFolder.current.url
        let installation = try emptyApplication(in: directory, stating: ["OSAScriptingDefinitionIsDynamic": "YES"])
        let file = directory.appending(component: "app.sdef")
        let store = ScriptingDictionaries(.init(cacheDirectory: nil, fallbackDefinition: { _ in file }))
        let found = try await ScriptingDictionaries.command(.name("beta"), taking: []) { refreshing throws(ApplicationError) in
            try ApplicationError.catching { try sdef(command: refreshing ? "beta" : "alpha", code: refreshing ? "FixtBeta" : "FixtAlpa").write(to: file) }
            return try await store.dictionary(of: installation)
        }
        expectNoDifference(found.command.name, "beta")
    }

    @Test func evictsFailedBundleLoadAndSucceedsOnceFallbackAppears() async throws {
        let directory = try TemporaryFolder.current.url
        let installation = try emptyApplication(in: directory)
        let fallback = directory.appending(component: "fallback.sdef")
        let cache = ScriptingDictionaries(.init(cacheDirectory: nil, fallbackDefinition: { _ in fallback }), capacity: 1)

        let failure = try await #require(throws: ApplicationError.self) { try await cache.dictionary(of: installation) }
        #expect(failure.is(\.undeclared))

        try sdef(command: "open", code: "aevtodoc").write(to: fallback)
        let loaded = try await cache.dictionary(of: installation)
        expectNoDifference(loaded.commands.map(\.name), ["open"])
    }
}

struct ScriptingCommandTests {
    @Test(arguments: [("alpha", true, [false]), ("beta", true, [false, true]), ("beta", false, [false])]) func readsAGrowingDictionaryAgainForACommandItLacks(
        name: String, isDynamic: Bool, reads: [Bool]
    ) async throws {
        var asked: [Bool] = []
        let found = await Result { () async throws(ApplicationError) in
            try await ScriptingDictionaries.command(.name(name), taking: []) { refreshing throws(ApplicationError) in
                asked.append(refreshing)
                var dictionary = try ScriptingDictionary(definition: sdef(command: refreshing ? "beta" : "alpha", code: refreshing ? "FixtBeta" : "FixtAlpa"))
                dictionary.isDynamic = isDynamic
                return dictionary
            }.command.name
        }
        expectNoDifference(asked, reads)
        expectNoDifference(found[case: \.success], reads.last == true || name == "alpha" ? name : nil)
    }

    @Test func sendsTheEventsEveryApplicationTakesWithoutADictionary() async throws {
        let (dictionary, quit) = try await ScriptingDictionaries.command(.name("quit"), taking: ["saving"]) { _ throws(ApplicationError) in throw .undeclared }
        let event = try dictionary.event(quit, ["saving": .enumerator("no  ")], to: 1, activation: .preserveForeground)
        expectNoDifference([event.eventClass, event.eventID], [AEEventClass(kCoreEventClass), AEEventID(kAEQuitApplication)])
        expectNoDifference(event.paramDescriptor(forKeyword: AEKeyword(keyAESaveOptions))?.enumCodeValue, FourCharCode(kAENo))
    }
}
