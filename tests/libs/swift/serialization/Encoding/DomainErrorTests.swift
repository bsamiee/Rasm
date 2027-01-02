internal import CasePaths
internal import CustomDump
internal import Encoding
internal import Foundation
internal import PropertyBased
internal import Synchronization
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [FAILURES]

private struct CodedFailure: Error { let code: Int }
private struct Miss: RepresentativeError { let subject: String }
private struct OtherFailure: LocalizedError { let errorDescription: String? }
private struct PlainFailure: LocalizedError { let errorDescription: String? }

private struct Advice: LocalizedError {
    let text: any CustomStringConvertible & Sendable

    var recoverySuggestion: String? { text.description }
}

private struct Refusal: StatusCode {
    let code: Int32

    var name: String { "refused" }
}

private struct DebuggedFailure: CustomNSError, LocalizedError {
    var errorDescription: String? { "refused" }
    var errorUserInfo: [String: Any] { [NSDebugDescriptionErrorKey: "by policy"] }
}

private final class CyclicFailure: CustomNSError, Sendable {
    private let underlying = Mutex<CyclicFailure?>(nil)

    var errorUserInfo: [String: Any] { underlying.withLock { held in held.map { error in [NSUnderlyingErrorKey: error] } ?? [:] } }

    func setUnderlying(_ error: CyclicFailure?) { underlying.withLock { held in held = error } }
}

// --- [PAYLOADS]

private struct Opaque: Sendable { let value: Int }

private struct Tied: Hashable, CustomStringConvertible, Sendable {
    let id: Int

    var description: String { "same" }
}

private final class CountedText: CustomStringConvertible, Sendable {
    private let reads = Atomic(0)

    var description: String { "read \(reads.add(1, ordering: .relaxed).newValue)" }
}

@CaseDescription private enum Resource: Equatable, Sendable {
    case commandQueue
    case texture(width: Int, height: Int)
}

// --- [DOMAIN_ERRORS]

@CasePathable @DomainError private enum SampleError: ClassifyingError, Equatable {
    case notOnConsole
    case missingASCII
    case httpServerError
    case noHTTPResponse
    case metal4Unsupported
    case `default`
    case waited(Duration, optional: Int?)
    case pair(Int, String)
    case bounded(Int?, Int?)
    case grouped((String, PlainFailure))
    case nested([[Int?]])
    case titled(Set<String>)
    case tied(Set<Tied>)
    case sized([String: Int])
    case unavailable(Resource)
    case counted(CountedText)
    case caused(any Error)
    case opaque(Opaque)
    case failed([String: PlainFailure])
    case aggregate(function: String)
    case cancelled

    init(classifying error: any Error) {
        self =
            switch error {
            case is CancellationError: .cancelled
            default: .caused(error)
            }
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.reason == rhs.reason }
}

@DomainError private enum StatedError {
    case denied(Int)
    case ended

    var errorDescription: String? { "Account refused" }

    var recoverySuggestion: String? {
        switch self {
        case .denied: "Sign in again"
        case .ended: nil
        }
    }
}

@DomainError private enum LabeledAggregate: Equatable {
    case first
    case second
    case aggregate(causes: [Self])
}

@DomainError private enum UnlabeledAggregate: AggregateError, Equatable {
    case first
    case second
    case aggregate(_ failures: [Self])
}

@DomainError private enum Stepped: RepresentativeError {
    case ended
    case blocked(PlainFailure)
}

@DomainError private enum Routed {
    case undelivered

    var underlyingErrors: [any Error] { [offline] }
}

@DomainError private enum NumericFailure { case aggregate([Int]) }
private enum Session { @DomainError enum Failure { case ended } }

// --- [CASES]

private let offline = PlainFailure(errorDescription: "offline")
private let statedErrors: [(any DomainError, String)] = [
    (SampleError.notOnConsole, #"{"_tag":"SampleError","message":"not on console","reason":"notOnConsole","values":[]}"#),
    (SampleError.missingASCII, #"{"_tag":"SampleError","message":"missing ascii","reason":"missingASCII","values":[]}"#),
    (SampleError.httpServerError, #"{"_tag":"SampleError","message":"http server error","reason":"httpServerError","values":[]}"#),
    (SampleError.noHTTPResponse, #"{"_tag":"SampleError","message":"no http response","reason":"noHTTPResponse","values":[]}"#),
    (SampleError.metal4Unsupported, #"{"_tag":"SampleError","message":"metal 4 unsupported","reason":"metal4Unsupported","values":[]}"#),
    (SampleError.default, #"{"_tag":"SampleError","message":"default","reason":"default","values":[]}"#),
    (SampleError.waited(.seconds(2), optional: nil), #"{"_tag":"SampleError","message":"waited 2s","reason":"waited","values":["2s"]}"#),
    (SampleError.waited(.milliseconds(250), optional: 7), #"{"_tag":"SampleError","message":"waited 250ms, 7","reason":"waited","values":["250ms","7"]}"#),
    (SampleError.nested([[1, nil, 2], []]), #"{"_tag":"SampleError","message":"nested 1, 2","reason":"nested","values":["1, 2"]}"#),
    (SampleError.unavailable(.commandQueue), #"{"_tag":"SampleError","message":"unavailable command queue","reason":"unavailable","values":["command queue"]}"#),
    (SampleError.unavailable(.texture(width: 3, height: 4)), #"{"_tag":"SampleError","message":"unavailable texture 3, 4","reason":"unavailable","values":["texture 3, 4"]}"#),
    (SampleError.grouped(("a", offline)), #"{"_tag":"SampleError","cause":{"message":"offline","name":"PlainFailure"},"message":"grouped a offline","reason":"grouped","values":["a offline"]}"#),
    (
        SampleError.caused(SampleError.pair(3, "items")),
        #"{"_tag":"SampleError","cause":{"_tag":"SampleError","message":"pair 3, items","reason":"pair","values":["3","items"]},"message":"caused pair 3, items","reason":"caused","values":["pair 3, items"]}"#
    ), (StatedError.denied(403), #"{"_tag":"StatedError","message":"denied 403","reason":"denied","recoverySuggestion":"Sign in again","values":["403"]}"#),
    (Session.Failure.ended, #"{"_tag":"Session.Failure","message":"ended","reason":"ended","values":[]}"#), (Stepped.ended, #"{"_tag":"Stepped","message":"ended","reason":"ended","values":[]}"#),
    (Routed.undelivered, #"{"_tag":"Routed","cause":{"message":"offline","name":"PlainFailure"},"message":"undelivered","reason":"undelivered","values":[]}"#),
    (SampleError.waited(.microseconds(300), optional: nil), #"{"_tag":"SampleError","message":"waited 300μs","reason":"waited","values":["300μs"]}"#),
    (SampleError.aggregate(function: "max"), #"{"_tag":"SampleError","message":"aggregate max","reason":"aggregate","values":["max"]}"#),
    (NumericFailure.aggregate([1, 2]), #"{"_tag":"NumericFailure","message":"aggregate 1, 2","reason":"aggregate","values":["1, 2"]}"#)
]

private let comparedErrors: [(SampleError, SampleError, Bool)] = {
    let failures = Dictionary(uniqueKeysWithValues: (0..<20).map { index in ("\(index)", PlainFailure(errorDescription: "\(index)")) })
    var roomyFailures = failures
    roomyFailures.reserveCapacity(1_000)
    return [
        (.notOnConsole, .notOnConsole, true), (.notOnConsole, .cancelled, false), (.pair(1, "a"), .pair(1, "a"), true), (.pair(1, "a"), .pair(1, "b"), false),
        (.bounded(1, nil), .bounded(1, nil), true), (.bounded(1, nil), .bounded(nil, 1), false), (.titled(["a", "b"]), .titled(["b", "a"]), true), (.titled(["a, b"]), .titled(["a", "b"]), false),
        (.tied([Tied(id: 1), Tied(id: 2)]), .tied([Tied(id: 2), Tied(id: 1)]), true), (.tied([Tied(id: 1)]), .tied([Tied(id: 2)]), false),
        (.caused(NSError(domain: "Test", code: 1)), .caused(NSError(domain: "Test", code: 1)), true), (.caused(NSError(domain: "Test", code: 1)), .caused(NSError(domain: "Test", code: 2)), false),
        (.caused(CodedFailure(code: 1)), .caused(CodedFailure(code: 2)), false), (.caused(CodedFailure(code: 1)), .caused(CodedFailure(code: 1)), true),
        (.opaque(Opaque(value: 1)), .opaque(Opaque(value: 1)), true), (.opaque(Opaque(value: 1)), .opaque(Opaque(value: 2)), false), (.failed(failures), .failed(roomyFailures), true),
        (.caused(offline), .caused(OtherFailure(errorDescription: "offline")), false), (.caused(SampleError.pair(1, "a")), .caused(SampleError.pair(1, "a")), true)
    ]
}()

private let encodedCauses: [(any Error, EncodedError.Causes, Int, String)] = {
    let name = String(reflecting: ChainedError.self)
    let deep = (0..<3).reversed().reduce(ChainedError(label: "d3", underlying: nil)) { inner, depth in ChainedError(label: "d\(depth)", underlying: inner) }
    let branch = ChainedError(label: "deep", underlying: Miss(subject: "button"))
    let leaves: [any Error] = (0..<64).map { index in ChainedError(label: "leaf \(index)", underlying: nil) }
    let stated = SampleError.caused(Miss(subject: "button"))
    let blocked = Stepped.blocked(offline)
    return [
        (deep, .promoted, 2, #"{"cause":{"cause":{"message":"d2","name":"\#(name)"},"message":"d1","name":"\#(name)"},"message":"d0","name":"\#(name)"}"#),
        (MultiCauseError(causes: [branch, Miss(subject: "window")]), .promoted, 2, #"{"subject":"window"}"#), (MultiCauseError(causes: leaves + [branch]), .promoted, 2, #"{"subject":"button"}"#),
        (stated, .promoted, 2, #"{"subject":"button"}"#),
        (stated, .nested, 2, #"{"_tag":"SampleError","cause":{"subject":"button"},"message":"caused Miss(subject: \"button\")","reason":"caused","values":["Miss(subject: \"button\")"]}"#),
        (blocked, .promoted, 0, #"{"_tag":"Stepped","message":"blocked offline","reason":"blocked","values":["offline"]}"#),
        (blocked, .promoted, 1, #"{"_tag":"Stepped","cause":{"message":"offline","name":"PlainFailure"},"message":"blocked offline","reason":"blocked","values":["offline"]}"#)
    ]
}()

// --- [TESTS] ---------------------------------------------------------------------------

struct DomainErrorTests {
    @Test(arguments: statedErrors) private func statesItsCaseAndPayload(error: any DomainError, expected: String) throws { expectNoDifference(try json(error), expected) }
    @Test(arguments: comparedErrors) private func comparesCaseAndPayload(left: SampleError, right: SampleError, equal: Bool) { expectNoDifference(left == right, equal) }

    @Test func formatsAPayloadOnceForItsValuesAndMessage() throws {
        expectNoDifference(try json(SampleError.counted(CountedText())), #"{"_tag":"SampleError","message":"counted read 1","reason":"counted","values":["read 1"]}"#)
    }

    @Test func keepsAStatedDescriptionForPeopleAndTheReasonForReaders() {
        expectNoDifference(StatedError.denied(403).errorDescription, "Account refused")
        expectNoDifference(StatedError.denied(403).reason.description, "denied 403")
        expectNoDifference(SampleError.caused(StatedError.denied(403)).errorDescription, "caused Account refused")
        expectNoDifference(SampleError.caused(DebuggedFailure()).errorDescription, "caused refused by policy")
    }

    @Test func ordersUnorderedPayloadsByTheirText() async {
        await propertyCheck(
            input: Gen.lowercaseLetter.string(of: 1...4).array(of: 1...12),
            perform: { names in
                let expected = Set(names).sorted().joined(separator: ", ")
                expectNoDifference(SampleError.titled(Set(names)).reason.values, [expected])
                expectNoDifference(SampleError.titled(Set(names.reversed())).reason.values, [expected])
                expectNoDifference(
                    SampleError.sized(Dictionary(names.map { name in (name, 1) }) { first, _ in first }).reason.values, [Set(names).sorted().map { name in "\(name) 1" }.joined(separator: ", ")])
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func foundationReadsTheUnderlyingErrors() {
        let error = SampleError.caused(offline) as NSError
        expectNoDifference(error.domain, "SampleError")
        expectNoDifference(error.underlyingErrors.map(\.localizedDescription), ["offline"])
        expectNoDifference((SampleError.pair(1, "a") as NSError).underlyingErrors.count, 0)
    }

    @Test func suggestsWhatTheErrorBehindItSuggests() {
        expectNoDifference(SampleError.failed(["a": offline]).recoverySuggestion, nil)
        expectNoDifference(SampleError.caused(Advice(text: "Sign in again")).recoverySuggestion, "Sign in again")
        let failed = NSError(domain: "Advice", code: 1, userInfo: [NSLocalizedDescriptionKey: "Offline.", NSLocalizedRecoverySuggestionErrorKey: "Reconnect."])
        expectNoDifference(failed.userMessage, "Offline. Reconnect.")
    }

    @Test func readsTheSuggestionOfACauseOnceHoweverDeepItLies() throws {
        let (direct, nested) = (CountedText(), CountedText())
        let suggested = try #require((Advice(text: direct) as NSError).localizedRecoverySuggestion)
        expectNoDifference((0..<4).reduce(SampleError.caused(Advice(text: nested))) { error, _ in .caused(error) }.underlyingRecoverySuggestion, suggested)
        expectNoDifference(nested.description, direct.description)
    }

    @Test func statesTheNameAndCodeOfAStatus() {
        let error = Refusal(code: 5) as NSError
        expectNoDifference(error.code, 5)
        expectNoDifference(error.localizedDescription, "refused")
    }

    @Test func describesPayloadsThroughCaseDescriptionAndDistinguishesAggregateSemantics() {
        expectNoDifference(Resource.commandQueue.description, "command queue")
        expectNoDifference(Resource.texture(width: 3, height: 4).description, "texture 3, 4")
        let labeled = LabeledAggregate.aggregate(causes: [.first, .second])
        let unlabeled = UnlabeledAggregate.aggregate([.first, .second])
        expectNoDifference(labeled.reason.values, ["first\nsecond"])
        expectNoDifference(unlabeled.reason.values, ["first", "second"])
        expectNoDifference(unlabeled.errors, [.first, .second])
        #expect(ErrorReason("aggregate", [[SampleError.notOnConsole]]) != ErrorReason("aggregate", aggregating: [SampleError.notOnConsole]))
    }

    @Test(arguments: [(CancellationError(), .cancelled), (SampleError.pair(1, "a"), .pair(1, "a")), (offline, .caused(offline))] as [(any Error, SampleError)])
    private func classifiesForeignErrorsAndKeepsItsOwn(thrown: any Error, expected: SampleError) { #expect(throws: expected) { try SampleError.catching { () throws -> Int in throw thrown } } }
}

struct ErrorCauseTests {
    @Test func visitsTheSingleCauseBeforeTheAdditionalCauses() {
        struct Failure: CustomNSError {
            let errorCode = 7
            var errorUserInfo: [String: Any] {
                [NSUnderlyingErrorKey: NSError(domain: "Test", code: 3), NSMultipleUnderlyingErrorsKey: [NSError(domain: "Test", code: 11), NSError(domain: "Test", code: 5)]]
            }
        }
        let causes = Failure().causes(maximumDepth: 1)
        expectNoDifference(causes.map { ($0.error as NSError).code }, [7, 3, 11, 5])
        expectNoDifference(causes.map(\.parent), [nil, 0, 0, 0])
    }

    @Test func walksCausesBreadthFirstAndEndsACycleAtItsAncestor() throws {
        let tooDeep = NSError(domain: "Test", code: 100)
        let shared = NSError(domain: "Test", code: 99, userInfo: [NSUnderlyingErrorKey: tooDeep])
        let left = NSError(domain: "Test", code: 20, userInfo: [NSUnderlyingErrorKey: shared])
        let diamond = MultiCauseError(causes: [left, MultiCauseError(causes: [shared], code: 10)], code: 0)
        let walked = diamond.causes()
        expectNoDifference(walked.map { found in (found.error as NSError).code }, [0, 20, 10, 99, 99])
        expectNoDifference(walked.map(\.parent), [nil, 0, 0, 1, 2])
        expectNoDifference(walked.map(\.depth), [0, 1, 1, 2, 2])

        let (first, second) = (CyclicFailure(), CyclicFailure())
        first.setUnderlying(second)
        second.setUnderlying(first)
        defer { first.setUnderlying(nil) }
        expectNoDifference(first.causes(maximumDepth: 8).map { found in (found.error as AnyObject) === first }, [true, false])

        let sibling = MultiCauseError(causes: [shared, shared], code: 5)
        expectNoDifference(sibling.causes(maximumDepth: 1).map { found in (found.error as NSError).code }, [5, 99, 99])
        let expected = JSONValue.object([
            "name": .string(MultiCauseError.errorDomain), "message": .string(sibling.localizedDescription),
            "cause": .object(["name": .string(shared.domain), "message": .string(shared.localizedDescription)])
        ])
        expectNoDifference(try json(EncodedError(sibling, causes: .nested, maximumDepth: 1)), try json(expected))
    }

    @Test(.timeLimit(.minutes(1))) func endsWithTheLastCauseWhateverItsDepth() { expectNoDifference(NSError(domain: "Test", code: 1).causes(maximumDepth: .max).count, 1) }

    @Test(arguments: encodedCauses) private func encodesTheNearestRepresentativeOrTheNestedCauses(error: any Error, causes: EncodedError.Causes, depth: Int, expected: String) throws {
        expectNoDifference(try json(EncodedError(error, causes: causes, maximumDepth: depth)), expected)
    }

    @Test func encodesAResultAsItsValueOrItsErrorUnderOneKey() throws {
        let encoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes], dateEncodingStrategy: .fractionalISO8601)
        let results: [Result<Date, SampleError>] = [.success(Date(timeIntervalSince1970: 0.25)), .failure(.pair(3, "items"))]
        expectNoDifference(
            try json(results.map(EncodedResult.init), using: encoder),
            #"["1970-01-01T00:00:00.250Z",{"$error":{"_tag":"SampleError","message":"pair 3, items","reason":"pair","values":["3","items"]}}]"#)
    }

    @Test func statesTheCodingPathOfADecodingFailure() throws {
        let failure = #expect(throws: DecodingError.self) { try decoded([String: [Int]].self, #"{"request":[1,"two"]}"#) }
        let error = CodingError.decoding(try #require(failure))
        expectNoDifference(error.formattedCodingPath, "request/1")
        #expect(error.errorDescription?.contains("request/1") == true)
        #expect(SampleError.caused(error.originalError).reason.description.contains("request/1"))
    }

    @Test func missingKeysArePartOfTheFieldPath() throws {
        struct Item: Decodable { let title: String }
        let missing = try #require(throws: DecodingError.self) { try decoded([Item].self, "[{}]") }
        expectNoDifference(CodingError.decoding(missing).formattedCodingPath, "0/title")
        #expect(missing.fieldDescription.hasPrefix("0/title · "))
        expectNoDifference(missing.context?.codingPath.first?.intValue, 0)
    }
}
