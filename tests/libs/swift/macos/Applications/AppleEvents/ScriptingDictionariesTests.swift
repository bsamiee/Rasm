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

private let commandDiscovery: [(String, Bool, [Bool], String?)] = [
    ("alpha", true, [false], "alpha"), ("beta", true, [false, true], "beta"), ("beta", false, [false], nil)
]

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct ScriptingDictionariesTests {
    @Test func retriesFailedDiscoveryAndCachesTheFirstReadableFallbackUntilItsModificationDateAdvances() async throws {
        let directory = try TemporaryFolder.current.url
        let installation = try emptyApplication(in: directory)
        let malformed = directory.appending(component: "malformed.sdef")
        let fallback = directory.appending(component: "preferred.sdef")
        let later = directory.appending(component: "later.sdef")
        let cache = ScriptingDictionaries(.init(cacheDirectory: nil, fallbackDefinition: { _ in [malformed, fallback, later] }), capacity: 1)

        let failure = try await #require(throws: ApplicationError.self) { try await cache.dictionary(of: installation) }
        #expect(failure.is(\.undeclared))

        let initialDate = Date(timeIntervalSince1970: 1_700_000_000)
        try Data("<wrong-root/>".utf8).write(to: malformed)
        try sdef(command: "first", code: "FixtFrst").write(to: fallback)
        try sdef(command: "later", code: "FixtLate").write(to: later)
        try FileManager.default.setAttributes([.modificationDate: initialDate], ofItemAtPath: fallback.path(percentEncoded: false))
        let first = try await cache.dictionary(of: installation)
        expectNoDifference(first.commands.map(\.name), ["first"])

        try sdef(command: "revised", code: "FixtRevs").write(to: fallback)
        try FileManager.default.setAttributes([.modificationDate: initialDate], ofItemAtPath: fallback.path(percentEncoded: false))
        let hit = try await cache.dictionary(of: installation)
        expectNoDifference(hit.commands.map(\.name), ["first"])

        try FileManager.default.setAttributes([.modificationDate: initialDate.addingTimeInterval(2)], ofItemAtPath: fallback.path(percentEncoded: false))
        let refreshed = try await cache.dictionary(of: installation)
        expectNoDifference(refreshed.commands.map(\.name), ["revised"])
    }

    @Test func readsAGrowingDictionaryAgainWhereverItWasFound() async throws {
        let directory = try TemporaryFolder.current.url
        let installation = try emptyApplication(in: directory, stating: ["OSAScriptingDefinitionIsDynamic": "YES"])
        let file = directory.appending(component: "app.sdef")
        let store = ScriptingDictionaries(.init(cacheDirectory: nil, fallbackDefinition: { _ in [file] }))
        let stamped = Date(timeIntervalSince1970: 1_700_000_000)
        let found = try await ScriptingDictionaries.command(.name("beta"), taking: []) { refreshing throws(ApplicationError) in
            try ApplicationError.catching {
                try sdef(command: refreshing ? "beta" : "alpha", code: refreshing ? "FixtBeta" : "FixtAlpa").write(to: file)
                try FileManager.default.setAttributes([.modificationDate: stamped], ofItemAtPath: file.path(percentEncoded: false))
            }
            return try await store.dictionary(of: installation)
        }
        expectNoDifference(found.command.name, "beta")
    }
}

struct ScriptingCommandTests {
    @Test(arguments: commandDiscovery) func retriesOnlyAMissingCommandInADynamicDictionary(
        name: String, isDynamic: Bool, reads: [Bool], selected: String?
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
        expectNoDifference(found[case: \.success], selected)
        #expect((found[case: \.failure]?.is(\.unmatched) ?? false) == (selected == nil))
    }

    @Test func sendsTheEventsEveryApplicationTakesWithoutADictionary() async throws {
        let (dictionary, quit) = try await ScriptingDictionaries.command(.name("quit"), taking: ["saving"]) { _ throws(ApplicationError) in throw .undeclared }
        let event = try dictionary.event(quit, ["saving": .enumerator("no  ")], to: 1, activation: .preserveForeground)
        expectNoDifference([event.eventClass, event.eventID], [AEEventClass(kCoreEventClass), AEEventID(kAEQuitApplication)])
        expectNoDifference(event.paramDescriptor(forKeyword: AEKeyword(keyAESaveOptions))?.enumCodeValue, FourCharCode(kAENo))
    }
}
