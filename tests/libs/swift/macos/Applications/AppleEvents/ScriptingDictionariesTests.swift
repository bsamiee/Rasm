internal import CasePathsCore
internal import CoreServices.AE
internal import CustomDump
internal import Encoding
internal import Fixtures
internal import Foundation
internal import Processes
internal import Search
internal import TestSupport
internal import Testing

@testable internal import Applications

// --- [FIXTURES] ------------------------------------------------------------------------

private let growing: [(name: String, isDynamic: Bool, reads: [String], selected: String?)] = [
    ("alpha", true, ["alpha"], "alpha"), ("beta", true, ["alpha", "beta"], "beta"), ("beta", false, ["alpha"], nil)
]

private let needsConsent = ApplicationError.notPermitted(AppleEventStatus(OSStatus(errAEEventWouldRequireUserConsent)))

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

extension DefinitionSources {
    fileprivate init(installation: Installation, processes: [Int32] = [10], definition: @escaping @Sendable (Bool) async throws(ApplicationError) -> Data) {
        self.init(installation: installation, cache: nil, running: { processes.map { (ProcessInstance(pid: $0, started: 1), definition) } }, terminology: { nil })
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct ScriptingDictionariesTests {
    @Test(arguments: [false, true]) func onlyAStaticFallbackWaitsForRefreshOrANewerDate(dynamic: Bool) async throws {
        let directory = try TemporaryFolder.current.url
        let installation = try Installation(at: application("Fallback", ["OSAScriptingDefinitionIsDynamic": dynamic], in: directory))
        let sources = DefinitionSources(installation: installation, cache: nil, running: { [] }, terminology: { nil })
        let malformed = directory.appending(component: "malformed.sdef")
        let fallback = directory.appending(component: "preferred.sdef")
        let later = directory.appending(component: "later.sdef")
        let cache = ScriptingDictionaries(.init(cacheDirectory: nil, fallbackDefinition: { _ in [malformed, fallback, later] }), capacity: 1)

        await #expect(throws: ApplicationError.undeclared) { try await cache.dictionary(for: sources, by: nil) }

        try Data("<wrong-root/>".utf8).write(to: malformed)
        try write(sdef(command: "first", code: "FixtFrst"), to: fallback)
        try sdef(command: "later", code: "FixtLate").write(to: later)
        let first = try await cache.dictionary(for: sources, by: nil)
        expectNoDifference(first.commands.map(\.name), ["first"])

        try write(sdef(command: "revised", code: "FixtRevs"), to: fallback)
        let hit = try await cache.dictionary(for: sources, by: nil)
        expectNoDifference(hit.commands.map(\.name), [dynamic ? "revised" : "first"])
        let forced = try await cache.dictionary(for: sources, refreshing: true, by: nil)
        expectNoDifference(forced.commands.map(\.name), ["revised"])

        try write(sdef(command: "newer", code: "FixtNewr"), to: fallback, at: Date.testEpoch.addingTimeInterval(2))
        let refreshed = try await cache.dictionary(for: sources, by: nil)
        expectNoDifference(refreshed.commands.map(\.name), ["newer"])
    }

    @Test(arguments: [true, false]) func aDeclaredOrConvertedDictionaryNeedsNoRunningApplication(declared: Bool) async throws {
        let directory = try TemporaryFolder.current.url
        let bundle = try application("Static", declared ? ["OSAScriptingDefinition": "Terms.sdef"] : [:], in: directory)
        try write(sdef(command: "declared", code: "FixtDecl"), to: bundle.appending(path: "Contents/Resources/Terms.sdef"))
        let installation = try Installation(at: bundle)
        let reads = Recorded<String>()
        let sources = DefinitionSources(
            installation: installation, cache: nil,
            running: {
                reads.append("running")
                return []
            },
            terminology: {
                reads.append("converted")
                return sdef(command: "legacy", code: "FixtLgcy")
            })
        let dictionary = try await ScriptingDictionaries(.init(cacheDirectory: nil)).dictionary(for: sources, by: nil)
        expectNoDifference(dictionary.commands.map(\.name), [declared ? "declared" : "legacy"])
        expectNoDifference(reads.elements, declared ? [] : ["converted"])
    }

    @Test(arguments: growing) func asksARunningApplicationAgainOnlyForACommandItCanStillAdd(name: String, isDynamic: Bool, reads: [String], selected: String?) async throws {
        let installation = try Installation(at: application("Growing", ["OSAScriptingDefinitionIsDynamic": isDynamic ? "YES" : "NO"], in: TemporaryFolder.current.url))
        let store = ScriptingDictionaries(.init(cacheDirectory: nil))
        let read = Recorded<String>()
        let sources = DefinitionSources(installation: installation) { _ in
            let command = read.elements.isEmpty ? "alpha" : "beta"
            read.append(command)
            return sdef(command: command, code: "Fixt\(command.prefix(4))")
        }
        let found = await Result { () async throws(ApplicationError) in
            try await ScriptingDictionaries.command(.name(name), taking: []) { refreshing async throws(ApplicationError) in try await store.dictionary(for: sources, refreshing: refreshing, by: nil) }
                .command.name
        }
        expectNoDifference(read.elements, reads)
        expectNoDifference(found[case: \.success], selected)
        expectNoDifference(found[case: \.failure]?.is(\.unmatched), selected == nil ? true : nil)
    }

    @Test func asksForConsentOnceAReadingNeedsItAndRefusesToChooseBetweenProcesses() async throws {
        let installation = try Installation(at: application("Consent", in: TemporaryFolder.current.url))
        let store = ScriptingDictionaries(.init(cacheDirectory: nil))
        let prompts = Recorded<Bool>()
        let consenting = DefinitionSources(installation: installation) { prompting throws(ApplicationError) in
            prompts.append(prompting)
            try ApplicationError.require(prompting, needsConsent)
            return sdef(command: "prompted", code: "FixtPrmp")
        }
        await #expect(throws: needsConsent) { try await store.dictionary(for: consenting, by: nil) }
        let prompted = try await store.dictionary(for: consenting, prompting: true, by: nil)
        expectNoDifference(prompted.commands.map(\.name), ["prompted"])
        expectNoDifference(prompts.elements, [false, false, true])

        let ambiguous = DefinitionSources(installation: installation, processes: [11, 10]) { _ in sdef(command: "any", code: "FixtAnyy") }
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
