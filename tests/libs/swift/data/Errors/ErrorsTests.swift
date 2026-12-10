internal import CustomDump
internal import Darwin
public import Errors
internal import Foundation
internal import Synchronization
internal import Testing
internal import notify

// --- [TYPES] ---------------------------------------------------------------------------

private final class PhantomMarker {}

// --- [ERRORS] --------------------------------------------------------------------------

private struct SampleError: ModuleError, Equatable {
    @ErrorReason
    enum Reason: Equatable, Sendable {
        case notOnConsole
        case missingASCII
        case httpServerError
        case waited(Duration, optional: Int?)
        case pair(Int, String)
        case pairWithError(String, PlainLocalizedFailure)
        case `default`
        #if os(macOS)
            case macOSOnly
        #else
            case nonMacOS
        #endif
        #if true
            case enabledBranch(Int)
        #endif
    }

    let subject: String
    let reason: Reason
    let recoverySuggestion: String?

    init(subject: String, reason: Reason, recoverySuggestion: String? = nil) {
        self.subject = subject
        self.reason = reason
        self.recoverySuggestion = recoverySuggestion
    }
}

private struct CustomOverrideError: ModuleError, Equatable {
    @ErrorReason
    enum Reason: Equatable, Sendable {
        case denied(Int)
    }

    let subject: String
    let reason: Reason
    let overrideText: String

    var customMessage: String? { overrideText }
}

@ErrorReason
private enum TuplePayloadReason: Equatable, Sendable {
    case grouped((String, PlainLocalizedFailure))

    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
            case (.grouped(let left), .grouped(let right)): left == right
        }
    }
}

private struct TuplePayloadError: ModuleError, Equatable {
    let subject: String
    let reason: TuplePayloadReason
}

@ErrorReason
private enum PhantomGenericReason<Tag> {
    case empty
}

@ErrorReason
private enum UnconstrainedGenericReason<T> {
    case held(T)
}

@ErrorReason
private enum MixedGenericReason<Used, Phantom> {
    case held(Used)
}

@ErrorReason
private enum ConstrainedGenericReason<Payload: Equatable & Sendable>: Equatable, Sendable {
    case held(Payload)
}

@ErrorReason
private enum SendableGenericReason<Payload: Sendable> {
    case held(Payload)
}

public enum PublicExtensionReasonHost: Sendable {}

public extension PublicExtensionReasonHost {
    #if true
        @ErrorReason
        enum Nested {
            case ping(Int)
        }
    #endif
}

package enum PackageExtensionReasonHost {}

package extension PackageExtensionReasonHost {
    @ErrorReason
    enum Nested {
        case pong(String)
    }
}

@MainActor
@ErrorReason
private enum TopLevelIsolatedReason {
    case denied(String)
}

@MainActor
private struct IsolatedError: ModuleError, Equatable {
    @ErrorReason
    enum Reason: Equatable, Sendable {
        case denied(String)
    }

    let subject: String
    let reason: Reason
}

private enum PlainSwiftError: Error {
    case unrecognized
}

private final class CountingFact: ErrorFactFormattable, Equatable, Sendable {
    private let counter = Mutex(0)

    func formattedFact() -> String? {
        let count = counter.withLock { held in
            held += 1
            return held
        }
        return "call-\(count)"
    }

    static func == (lhs: CountingFact, rhs: CountingFact) -> Bool { lhs === rhs }
}

private struct CountingError: ModuleError, Equatable {
    @ErrorReason
    enum Reason: Equatable, Sendable {
        case sampled(CountingFact)

        static var errorTag: String { "CounterError" }
    }

    let subject: String
    let reason: Reason
}

private struct PlainLocalizedFailure: LocalizedError, Equatable {
    var errorDescription: String? { "localized failure" }
}

@ErrorReason
private enum RecoveryReason {
    case refused(PlainLocalizedFailure)
    case missing

    func recoverySuggestion(for subject: String) -> String? {
        switch self {
            case .refused: "Retry \(subject)"
            case .missing: nil
        }
    }
}

private struct CustomLocalizedFailure: CustomNSError, LocalizedError {
    static let errorDomain = "com.rasm.tests.custom"
    let errorCode = 42
    var errorDescription: String? { "custom failure" }
    var errorUserInfo: [String: Any] { [NSDebugDescriptionErrorKey: "debug detail"] }
}

private final class CyclicClassError: CustomNSError, Sendable {
    private let underlying = Mutex<CyclicClassError?>(nil)

    func setUnderlying(_ error: CyclicClassError?) {
        underlying.withLock { held in held = error }
    }

    var errorUserInfo: [String: Any] {
        underlying.withLock { held in held.map { error in [NSUnderlyingErrorKey: error] } ?? [:] }
    }
}

private struct MultiCauseError: CustomNSError, Sendable {
    let tag: Int
    let causes: [any Error & Sendable]

    var errorCode: Int { tag }

    var errorUserInfo: [String: Any] {
        [NSMultipleUnderlyingErrorsKey: causes]
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

private let missDescriptionCases: [(SearchError.Reason, String?, [String], String)] = [
    (.missing, "9", [], "No window matching 9"),
    (.missing, "9", ["a"], "No window matching 9, candidates: a"),
    (.missing, "  ", [], "No window"),
    (.missing, "  win  ", ["Window 1"], "No window matching win, nearest: Window 1"),
    (.missing, nil, [], "No window"),
    (.missing, nil, ["a"], "No window, candidates: a"),
    (.ambiguous, nil, ["#7", "#8"], "Multiple window, candidates: #7 and #8"),
    (.ambiguous, "win", ["Window 1", "Window 2"], "Multiple window matching win, nearest: Window 1 and Window 2"),
    (.ambiguous, "win", ["a1", "a2", "a3", "a4", "a5", "a6", "a7", "a8", "a9"], "Multiple window matching win, none of 9 candidates is near"),
    (.missing, "win", ["dialog", "Window 1", "window 2"], "No window matching win, nearest: Window 1 and window 2"),
    (.missing, "x", ["x1", "x2", "x3", "x4", "x5", "x6", "x7", "x8", "x9", "x10"], "No window matching x, nearest: x1, x2, x3, x4, x5, x6, x7, x8, and 2 more"),
    (.missing, "9", ["a", "b", "c", "d", "e", "f", "g", "h"], "No window matching 9, candidates: a, b, c, d, e, f, g, and h"),
    (.missing, "9", ["a", "b", "c", "d", "e", "f", "g", "h", "i"], "No window matching 9, none of 9 candidates is near"),
]

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct ErrorsTests {
    @Test
    func expandsErrorReasonWordsAcronymsConditionalsGenericsVisibilityAndIsolation() async throws {
        expectNoDifference(SampleError.Reason.notOnConsole.wireCase.label, "notOnConsole")
        expectNoDifference(SampleError.Reason.notOnConsole.wireCase.words, "not on console")
        expectNoDifference(SampleError.Reason.notOnConsole.wireCase.values, [])

        expectNoDifference(SampleError.Reason.missingASCII.wireCase.label, "missingASCII")
        expectNoDifference(SampleError.Reason.missingASCII.wireCase.words, "missing ascii")
        expectNoDifference(SampleError.Reason.httpServerError.wireCase.words, "http server error")

        #if os(macOS)
            expectNoDifference(SampleError.Reason.macOSOnly.wireCase.words, "mac os only")
        #endif
        expectNoDifference(SampleError.Reason.enabledBranch(9).wireCase.words, "enabled branch")
        expectNoDifference(SampleError.Reason.enabledBranch(9).wireCase.values, ["9"])

        let waited = SampleError.Reason.waited(.seconds(2), optional: nil)
        expectNoDifference(waited.wireCase.words, "waited")
        expectNoDifference(waited.wireCase.values, ["2s"])

        let waitedWithOptional = SampleError.Reason.waited(.milliseconds(250), optional: 7)
        expectNoDifference(waitedWithOptional.wireCase.values, ["250ms", "7"])

        let pairWithError = SampleError(subject: "step", reason: .pairWithError("a", PlainLocalizedFailure()))
        expectNoDifference(pairWithError.reason.wireCase.values, ["a", "localized failure"])
        expectNoDifference(pairWithError.errorUserInfo[NSUnderlyingErrorKey] as? PlainLocalizedFailure, PlainLocalizedFailure())

        let tupleError = TuplePayloadError(subject: "step", reason: .grouped(("a", PlainLocalizedFailure())))
        expectNoDifference(tupleError.reason.wireCase.values, ["a", "localized failure"])
        expectNoDifference(tupleError.errorUserInfo[NSUnderlyingErrorKey] as? PlainLocalizedFailure, PlainLocalizedFailure())

        expectNoDifference(SampleError.Reason.default.wireCase.label, "default")
        expectNoDifference(SampleError.Reason.default.wireCase.words, "default")

        let phantom: PhantomGenericReason<PhantomMarker> = .empty
        expectNoDifference(phantom.wireCase.label, "empty")
        expectNoDifference(phantom.wireCase.values, [])

        let unconstrained: UnconstrainedGenericReason<Int> = .held(7)
        expectNoDifference(unconstrained.wireCase.values, ["7"])

        let mixed: MixedGenericReason<String, PhantomMarker> = .held("ok")
        expectNoDifference(mixed.wireCase.values, ["ok"])

        expectNoDifference(ConstrainedGenericReason.held("ok").wireCase.values, ["ok"])
        expectNoDifference(SendableGenericReason.held("yes").wireCase.values, ["yes"])

        let publicDetails: (label: String, words: String, values: [String]) = PublicExtensionReasonHost.Nested.ping(4).wireCase
        expectNoDifference(publicDetails.values, ["4"])
        let packageDetails: (label: String, words: String, values: [String]) = PackageExtensionReasonHost.Nested.pong("hi").wireCase
        expectNoDifference(packageDetails.values, ["hi"])

        let topIsolated = await MainActor.run { TopLevelIsolatedReason.denied("policy") }
        expectNoDifference(topIsolated.wireCase.values, ["policy"])

        let isolated = IsolatedError(subject: "window", reason: .denied("accessibility"))
        expectNoDifference(isolated.reason.wireCase.values, ["accessibility"])
        expectNoDifference(isolated.errorDescription, "window denied accessibility")
    }

    @Test
    func encodesModuleErrorsHonoringOverridesAndEvaluatingReasonOnce() throws {
        let error = SampleError(subject: "session", reason: .pair(3, "items"), recoverySuggestion: "Unlock screen")
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let json = String(decoding: try encoder.encode(error), as: UTF8.self)
        expectNoDifference(
            json,
            #"{"_tag":"SampleError","message":"session pair 3, items","reason":"pair","recoverySuggestion":"Unlock screen","subject":"session","values":["3","items"]}"#,
        )

        let overridden = CustomOverrideError(subject: "account", reason: .denied(403), overrideText: "Custom account refusal")
        expectNoDifference(overridden.errorDescription, "Custom account refusal")
        let overriddenJson = String(decoding: try encoder.encode(overridden), as: UTF8.self)
        expectNoDifference(
            overriddenJson,
            #"{"_tag":"CustomOverrideError","message":"Custom account refusal","reason":"denied","subject":"account","values":["403"]}"#,
        )

        let counting = CountingError(subject: "probe", reason: .sampled(CountingFact()))
        let countingJson = String(decoding: try encoder.encode(counting), as: UTF8.self)
        expectNoDifference(
            countingJson,
            #"{"_tag":"CountingError","message":"probe sampled call-1","reason":"sampled","subject":"probe","values":["call-1"]}"#,
        )
    }

    @Test
    func domainErrorDerivesTagAndSubjectSpecificRecoveryAndPreservesUnderlyingCause() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let cause = PlainLocalizedFailure()
        let error = DomainError(subject: "session", reason: RecoveryReason.refused(cause))
        expectNoDifference(DomainError<RecoveryReason>.errorTag, "RecoveryError")
        expectNoDifference((error as NSError).domain, "RecoveryError")
        expectNoDifference(error.recoverySuggestion, "Retry session")
        expectNoDifference(error.errorUserInfo[NSUnderlyingErrorKey] as? PlainLocalizedFailure, cause)
        expectNoDifference(formatErrorFact(error), "session refused localized failure")
        expectNoDifference(
            String(decoding: try encoder.encode(error), as: UTF8.self),
            #"{"_tag":"RecoveryError","message":"session refused localized failure","reason":"refused","recoverySuggestion":"Retry session","subject":"session","values":["localized failure"]}"#,
        )
        expectNoDifference(DomainError(subject: "account", reason: RecoveryReason.refused(cause)).recoverySuggestion, "Retry account")
        let missing = DomainError(subject: "session", reason: RecoveryReason.missing)
        expectNoDifference(
            String(decoding: try encoder.encode(missing), as: UTF8.self),
            #"{"_tag":"RecoveryError","message":"session missing","reason":"missing","subject":"session","values":[]}"#,
        )
        expectNoDifference(UnconstrainedGenericReason<Int>.errorTag, "UnconstrainedGenericError")
        expectNoDifference(SampleError.Reason.errorTag, "SampleError")
    }

    @Test
    func domainErrorHonorsExplicitTagAndEvaluatesReasonOnce() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let error = DomainError(subject: "probe", reason: CountingError.Reason.sampled(CountingFact()))
        expectNoDifference(
            String(decoding: try encoder.encode(error), as: UTF8.self),
            #"{"_tag":"CounterError","message":"probe sampled call-1","reason":"sampled","subject":"probe","values":["call-1"]}"#,
        )
    }

    @Test
    func formatsFactsDeterministicallyAcrossContainersTuplesEnumsAndErrors() {
        let absent: Int? = nil
        let present: Int? = 9
        expectNoDifference(formatErrorFact(absent), nil)
        expectNoDifference(formatErrorFact(present), "9")
        expectNoDifference(formatErrorFact([absent, present, nil]), "9")
        expectNoDifference(formatErrorFact(Set(["b", "a"])), "a, b")
        expectNoDifference(formatErrorFact(["z": 1, "a": 2]), "a 2, z 1")
        expectNoDifference(formatErrorFact(Duration.seconds(3)), "3s")
        expectNoDifference(formatErrorFact((3, Duration.seconds(2))), "3 2s")
        expectNoDifference(formatErrorFact(("a", PlainLocalizedFailure())), "a localized failure")
        expectNoDifference(formatErrorFact((3, (Duration.seconds(2), absent))), "3 2s")
        expectNoDifference(formatErrorFact([(3, Duration.seconds(2))]), "3 2s")
        expectNoDifference(formatErrorFact(PlainSwiftError.unrecognized), "unrecognized")
        expectNoDifference(formatErrorFact(PlainLocalizedFailure()), "localized failure")
        expectNoDifference(formatErrorFact(CustomLocalizedFailure()), "custom failure debug detail")

        let search = SearchError(subject: "target", reason: .missing, query: "x", candidates: [])
        expectNoDifference(formatErrorFact(search), "No target matching x")
        let aggregate = AggregateError(
            first: SampleError(subject: "a", reason: .notOnConsole),
            remaining: [SampleError(subject: "b", reason: .notOnConsole)],
        )
        expectNoDifference(formatErrorFact(aggregate), "a not on console\nb not on console")
        expectNoDifference(formatErrorFact(SampleError.Reason.notOnConsole), "not on console")
        expectNoDifference(formatErrorFact(SampleError(subject: "host", reason: .notOnConsole)), "host not on console")
    }

    @Test
    func derivesMachAndNotifyStatusDescriptionsFromCodes() {
        let mach = MachStatus(KERN_INVALID_ARGUMENT)
        expectNoDifference(mach.errorCode, Int(KERN_INVALID_ARGUMENT))
        expectNoDifference(mach.errorDescription, mach.name)
        expectNoDifference(formatErrorFact(mach), mach.name)
        expectNoDifference(mach, MachStatus(KERN_INVALID_ARGUMENT))

        let notify = NotifyStatus(UInt32(bitPattern: NOTIFY_STATUS_INVALID_NAME))
        expectNoDifference(notify.errorCode, Int(NOTIFY_STATUS_INVALID_NAME))
        expectNoDifference(notify.errorDescription, notify.name)
        expectNoDifference(NotifyStatus(9999).name, "9999")
    }

    @Test
    func walksCausesBreadthFirstUpToDepthTwoWithoutCappingWideDepthOneTrees() {
        let d3 = NSError(domain: "Test", code: 3)
        let d2 = NSError(domain: "Test", code: 2, userInfo: [NSUnderlyingErrorKey: d3])
        let d1 = NSError(domain: "Test", code: 1, userInfo: [NSUnderlyingErrorKey: d2])
        let d0 = NSError(domain: "Test", code: 0, userInfo: [NSUnderlyingErrorKey: d1])

        let walked = ErrorCauseWalker(d0)
        expectNoDifference(walked.nodes.map(\.bridged.code), [0, 1, 2])
        expectNoDifference(walked.nodes.map(\.parent), [nil, 0, 1])
        expectNoDifference(walked.nodes.map(\.depth), [0, 1, 2])

        let shared = NSError(domain: "Test", code: 99)
        let left = MultiCauseError(tag: 10, causes: [shared])
        let right = MultiCauseError(tag: 20, causes: [shared])
        let diamond = MultiCauseError(tag: 0, causes: [left, right])
        let diamondWalk = ErrorCauseWalker(diamond)
        expectNoDifference(diamondWalk.nodes.map(\.bridged.code), [0, 10, 20, 99, 99])
        expectNoDifference(diamondWalk.nodes.map(\.parent), [nil, 0, 0, 1, 2])
        expectNoDifference(diamondWalk.nodes.map(\.depth), [0, 1, 1, 2, 2])

        let cyclic = CyclicClassError()
        cyclic.setUnderlying(cyclic)
        let cyclicWalk = ErrorCauseWalker(cyclic)
        expectNoDifference(cyclicWalk.nodes.count, 1)
        cyclic.setUnderlying(nil)

        let shallowMiss = SearchError(subject: "window", reason: .missing)
        let deepMiss = SearchError(subject: "button", reason: .missing)
        let competing = MultiCauseError(
            tag: 0,
            causes: [
                MultiCauseError(tag: 1, causes: [deepMiss]),
                shallowMiss,
            ],
        )
        let stopped = ErrorCauseWalker(competing, stoppingAt: { cause in cause is SearchError })
        expectNoDifference(stopped.nodes.last?.original as? SearchError, shallowMiss)
        expectNoDifference(stopped.nodes.last?.depth, 1)

        let depth2Target = SearchError(subject: "deep", reason: .missing, query: "item")
        let wideDepth1 = (0..<65).map { index in
            index == 64
                ? MultiCauseError(tag: index, causes: [depth2Target])
                : MultiCauseError(tag: index, causes: [])
        }
        let wideRoot = MultiCauseError(tag: 999, causes: wideDepth1)
        let wideWalk = ErrorCauseWalker(wideRoot, stoppingAt: { cause in cause is SearchError })
        expectNoDifference(wideWalk.nodes.last?.original as? SearchError, depth2Target)
        expectNoDifference(wideWalk.nodes.last?.depth, 2)
        expectNoDifference(wideWalk.nodes.count, 67)
    }

    @Test
    func stopsAtFirstMatchWithoutVisitingLaterSiblingsOrDeeperCauses() {
        let root = MultiCauseError(
            tag: 0,
            causes: [
                MultiCauseError(tag: 1, causes: [NSError(domain: "Test", code: 3), NSError(domain: "Test", code: 4)]),
                MultiCauseError(tag: 2, causes: [NSError(domain: "Test", code: 5)]),
            ],
        )
        var visited: [Int] = []
        let walked = ErrorCauseWalker(root) { error in
            let code = (error as NSError).code
            visited.append(code)
            return code == 4 || code == 5
        }
        expectNoDifference(visited, [0, 1, 2, 3, 4])
        expectNoDifference(walked.nodes.map(\.bridged.code), [0, 1, 2, 3, 4])
        expectNoDifference(walked.nodes.map(\.parent), [nil, 0, 0, 1, 1])

        let rootMatch = ErrorCauseWalker(root) { error in (error as NSError).code == 0 }
        expectNoDifference(rootMatch.nodes.map(\.bridged.code), [0])
    }

    @Test
    func preservesCodingContextOnDecodingAndEncodingErrors() {
        enum Keys: String, CodingKey { case item }
        let underlying = NSError(domain: "Inner", code: 7)
        let decoding = DecodingError.keyNotFound(
            Keys.item,
            DecodingError.Context(codingPath: [], debugDescription: "missing item", underlyingError: underlying),
        )
        let bridged = NSError.preservingCodingContext(decoding)
        expectNoDifference(bridged.userInfo[NSDebugDescriptionErrorKey] as? String, "missing item")
        expectNoDifference(bridged.userInfo[NSUnderlyingErrorKey] as? NSError, underlying)
        #expect(bridged.localizedDescription.contains("item"))
    }
}

@Suite
struct SearchErrorTests {
    @Test
    func encodesSearchReasonsWithPascalCaseTags() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let error: any HoistableError = SearchError(subject: "window", reason: .ambiguous, candidates: ["one", "two"])
        expectNoDifference(
            String(decoding: try encoder.encode(error), as: UTF8.self),
            #"{"_tag":"SearchError","candidates":["one","two"],"message":"Multiple window, candidates: one and two","reason":{"_tag":"Ambiguous"},"subject":"window"}"#,
        )
    }

    @Test(
        arguments: [
            ([7], "7", ["c"], .success(7)),
            ([], "9", ["a", "b"], .failure(SearchError(subject: "window", reason: .missing, query: "9", candidates: ["a", "b"]))),
            ([7, 8], nil, ["c"], .failure(SearchError(subject: "window", reason: .ambiguous, query: nil, candidates: ["#7", "#8"]))),
        ] as [([Int], String?, [String], Result<Int, SearchError>)]
    )
    func singlesOutOneMatch(matches: [Int], query: String?, candidates: [String], expected: Result<Int, SearchError>) {
        expectNoDifference(SearchError.single(matches, subject: "window", query: query, candidates: candidates, named: { match in "#\(match)" }), expected)
    }

    @Test(arguments: missDescriptionCases)
    func describesTheMissFromItsQueryAndCandidates(reason: SearchError.Reason, query: String?, candidates: [String], expected: String) {
        expectNoDifference(SearchError(subject: "window", reason: reason, query: query, candidates: candidates).localizedDescription, expected)
    }

    @Test
    func preservesOriginalQueryOnModelRanksNearestByTierAndMatchesRepeatedTokenParity() {
        let blank = SearchError(subject: "window", reason: .missing, query: "   ", candidates: ["a"])
        expectNoDifference(blank.query, "   ")
        expectNoDifference(blank.localizedDescription, "No window, candidates: a")

        let ranked = SearchError(subject: "window", reason: .missing, query: "win", candidates: ["Rewind", "Window 1", "window 2"])
        expectNoDifference(ranked.localizedDescription, "No window matching win, nearest: Window 1, window 2, and Rewind")

        let repeated = SearchError(subject: "window", reason: .missing, query: "open open", candidates: ["Open Window", "Open Open"])
        expectNoDifference(repeated.localizedDescription, "No window matching open open, nearest: Open Open")
    }
}
