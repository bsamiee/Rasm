internal import CasePathsCore
internal import CoreServices.AE
internal import CustomDump
internal import Encoding
internal import Foundation
internal import Processes
internal import Search
internal import TestSupport
internal import Testing

@testable internal import Applications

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
    let info = ["CFBundleIdentifier": "com.example.missing", "CFBundleVersion": "100", "CFBundlePackageType": "APPL"]
    try PropertyListEncoder().encode(info.merging(extra) { _, stated in stated }).write(to: contents.appending(component: "Info.plist"))
    return try Installation(at: bundle)
}

private let growing: [(name: String, isDynamic: Bool, reads: [String], selected: String?)] = [
    ("alpha", true, ["alpha"], "alpha"), ("beta", true, ["alpha", "beta"], "beta"), ("beta", false, ["alpha"], nil)
]

private let needsConsent = ApplicationError.notPermitted(AppleEventStatus(OSStatus(errAEEventWouldRequireUserConsent)))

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

    @Test(arguments: growing) func asksARunningApplicationAgainOnlyForACommandItCanStillAdd(name: String, isDynamic: Bool, reads: [String], selected: String?) async throws {
        let installation = try emptyApplication(in: TemporaryFolder.current.url, stating: isDynamic ? ["OSAScriptingDefinitionIsDynamic": "YES"] : [:])
        let store = ScriptingDictionaries(.init(cacheDirectory: nil))
        let read = Recorded<String>()
        let sources = DefinitionSources(
            installation: installation, cache: nil,
            running: {
                [
                    (
                        ProcessInstance(pid: 10, started: 1),
                        { _ in
                            let command = read.elements.isEmpty ? "alpha" : "beta"
                            read.append(command)
                            return sdef(command: command, code: "Fixt\(command.prefix(4))")
                        }
                    )
                ]
            }, terminology: { nil })
        let found = await Result { () async throws(ApplicationError) in
            try await ScriptingDictionaries.command(.name(name), taking: []) { refreshing async throws(ApplicationError) in try await store.dictionary(for: sources, refreshing: refreshing, by: nil) }
                .command.name
        }
        expectNoDifference(read.elements, reads)
        expectNoDifference(found[case: \.success], selected)
        expectNoDifference(found[case: \.failure]?.is(\.unmatched), selected == nil ? true : nil)
    }

    @Test func asksForConsentOnceAReadingNeedsItAndRefusesToChooseBetweenProcesses() async throws {
        let installation = try emptyApplication(in: TemporaryFolder.current.url)
        let store = ScriptingDictionaries(.init(cacheDirectory: nil))
        let prompts = Recorded<Bool>()
        let consenting = DefinitionSources(
            installation: installation, cache: nil,
            running: {
                [
                    (
                        ProcessInstance(pid: 10, started: 1),
                        { prompting throws(ApplicationError) in
                            prompts.append(prompting)
                            try ApplicationError.require(prompting, needsConsent)
                            return sdef(command: "prompted", code: "FixtPrmp")
                        }
                    )
                ]
            }, terminology: { nil })
        await #expect(throws: needsConsent) { try await store.dictionary(for: consenting, by: nil) }
        let prompted = try await store.dictionary(for: consenting, prompting: true, by: nil)
        expectNoDifference(prompted.commands.map(\.name), ["prompted"])
        expectNoDifference(prompts.elements, [false, false, true])

        let running: [(process: ProcessInstance, definition: @Sendable (Bool) async throws(ApplicationError) -> Data)] = [11, 10].map { pid in
            (ProcessInstance(pid: pid, started: 1), { _ in sdef(command: "any", code: "FixtAnyy") })
        }
        let ambiguous = DefinitionSources(installation: installation, cache: nil, running: { running }, terminology: { nil })
        let refusal = try await #require(throws: ApplicationError.self) { try await store.dictionary(for: ambiguous, by: nil) }
        expectNoDifference(refusal[case: \.unmatched]?.candidates, ["10@1", "11@1"])
    }

    @Test func sendsTheEventsEveryApplicationTakesWithoutADictionary() async throws {
        let (dictionary, quit) = try await ScriptingDictionaries.command(.name("quit"), taking: ["saving"]) { _ throws(ApplicationError) in throw .undeclared }
        let event = try dictionary.event(quit, ["saving": .enumerator("no  ")], to: 1, activation: .preserveForeground)
        expectNoDifference([event.eventClass, event.eventID], [AEEventClass(kCoreEventClass), AEEventID(kAEQuitApplication)])
        expectNoDifference(event.paramDescriptor(forKeyword: AEKeyword(keyAESaveOptions))?.enumCodeValue, FourCharCode(kAENo))
    }
}
