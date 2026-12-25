internal import AppKit
internal import AsyncAlgorithms
internal import CoreGraphics
internal import CustomDump
internal import Encoding
internal import Foundation
internal import Host
internal import Keyboard
internal import Search
internal import Tagged
internal import TestSupport
internal import Testing
internal import WindowServer

@testable internal import Applications
@testable internal import Automation
@testable internal import Desktop
@testable internal import JSONRPC
@testable internal import Processes

// --- [OPERATIONS] ----------------------------------------------------------------------

private func written(_ value: some Encodable) throws -> String {
    let encoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes])
    return String(decoding: try encoder.encode(value), as: UTF8.self)
}

private func read<Value: Decodable>(_: Value.Type, _ text: String) throws -> Value { try JSONDecoder().decode(Value.self, from: Data(text.utf8)) }

private func assertDecodedRequest(_ method: String, _ request: AutomationRequest) {
    switch (method, request) {
    case ("subscribe", .subscribe): break
    case ("installations", .installations(name: "Finder")): break
    case ("installation", .installation): break
    case ("pasteboard", .pasteboard(content: true)): break
    case ("watch", .watch(_, mode: .active)): break
    case ("release", .release): break
    case ("interface", .interface(_, scope: .rows(ref: 3, from: 0, count: 25), known: .some)): break
    case ("intern", .intern(_, locators: let locators)): expectNoDifference(locators.count, 2)
    case ("installationsOpening", .installationsOpening): break
    case ("launch", .launch(_, documents: let documents, _, _, new: true, _)): expectNoDifference(documents.count, 1)
    case ("act", .act(_, steps: _, record: .some, observe: let observe?, through: .window, batch: .independent)): expectNoDifference(observe, [.files, .pixels])
    case ("activate", .activate): break
    case ("quit", .quit(_, mode: .discarding, within: let limit?)): expectNoDifference(limit.duration, .seconds(5))
    case ("dictionary", .dictionary): break
    case ("execute", .execute(_, arguments: let arguments)): expectNoDifference(arguments["flag"] != nil, true)
    case ("capture", .capture(_, _, longestSide: .some, mode: .still)): break
    case ("capture", .capture(_, _, longestSide: nil, mode: .recording)): break
    case ("screen", .screen(longestSide: .some)): break
    case ("scale", .scale(image: let bytes, longestSide: let side)):
        expectNoDifference(bytes, Data([1, 2, 3, 4]))
        expectNoDifference(side.rawValue, 512)
    case ("diagnostics", .diagnostics(application: .some, folders: let folders, since: .some, limit: 25, find: "timeout")): expectNoDifference(folders.count, 1)
    default: Issue.record("Unexpected decoded request \(method) -> \(request)")
    }
}

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Named: Decodable { let method: String }

private struct RecordedMessages: Decodable {
    static let recorded = Result { try JSONDecoder().decode(Self.self, from: Data(contentsOf: try #require(Bundle.module.url(forResource: "server-messages", withExtension: "json")))) }

    let requests: [[String: JSONValue]]
    let pushes: [[String: JSONValue]]
    let failures: [[String: JSONValue]]

    var lines: [String] {
        get throws {
            try requests.map { request in
                String(decoding: try JSONEncoder(outputFormatting: .sortedKeys).encode(request.merging(["jsonrpc": .string("2.0"), "id": .string("recorded")]) { _, stated in stated }), as: UTF8.self)
            } + [#"{"jsonrpc":"2.0","id":"without-params","method":"subscribe"}"#]
        }
    }
}

private enum WireFixture {
    static let appleEventDate = "2026-04-01T12:34:56.789Z"
    static let date = Date(timeIntervalSince1970: 1_775_046_896.789)
}

private let changes: [InstanceEvent.Change] = [
    .started(identifier: "com.apple.TextEdit", name: "TextEdit", url: URL(filePath: "/System/Applications/TextEdit.app", directoryHint: .notDirectory)),
    .opened(container: 1, kind: .dialog, title: "Save", text: ["Save changes?"], buttons: [.init(ref: 2, label: "Save")]), .closed(container: 1, kind: .dialog, title: "Save", front: "win:0"),
    .prompting(
        container: 1, kind: .prompt, title: "Password", text: ["Enter password"], answers: [.init(ref: 2, label: "Unlock")], default: 2, cancel: 3, close: 4, secure: .init(ref: 5, label: "Password"),
        activation: .foreground), .consenting(granted: true), .focused(control: 2, kind: .text), .value(control: 2, kind: .text, value: .text(value: "hello")),
    .selection(control: 3, kind: .choice, evidence: .marked), .hidden(hidden: true), .status(status: .responding), .announced(text: "Saved", priority: .high),
    .reported(report: CrashReport(url: URL(filePath: "/Library/Logs/DiagnosticReports/TextEdit.ips", directoryHint: .notDirectory), kind: .spin, date: WireFixture.date, pid: 42)),
    .sampled(report: URL(filePath: "/tmp/sample.txt", directoryHint: .notDirectory))
]

// --- [TESTS] ---------------------------------------------------------------------------

struct ProtocolTests {

    // --- [REQUESTS]

    @Test func readsEachScopeTypeScriptWritesByTag() throws {
        let scopes: [InterfaceTree.ReadScope] = try read(
            [InterfaceTree.ReadScope].self,
            #"[{"_tag":"application"},{"_tag":"container","ref":4},{"_tag":"menu","ref":6},{"_tag":"rows","ref":8,"from":20,"count":10},{"_tag":"text","ref":5},{"_tag":"menus"}]"#)
        expectNoDifference(scopes.map(String.init(describing:)), ["application", "container(ref: 4)", "menu(ref: 6)", "rows(ref: 8, from: 20, count: 10)", "text(ref: 5)", "menus"])
    }

    @Test func readsEachCaptureSourceTypeScriptWritesByTag() throws {
        expectNoDifference(
            try read([Capture.Source].self, #"[{"_tag":"windows","numbers":[12,13]},{"_tag":"element","ref":5},{"_tag":"region","frame":[[10,20],[300,200]]}]"#),
            [.windows(numbers: [12, 13]), .element(ref: 5), .region(frame: CGRect(x: 10, y: 20, width: 300, height: 200))])
    }

    @Test(arguments: [#"{"_tag":"window","ref":4}"#, #"{"container":{"ref":4}}"#]) func refusesScopeWithNoTagNamingCase(text: String) {
        #expect(throws: DecodingError.self) { try read(InterfaceTree.ReadScope.self, text) }
    }

    @Test(
        arguments: [
            (#"{"_tag":"press","at":4}"#, .press(.press)), (#"{"_tag":"press","at":4,"action":"AXShowMenu"}"#, .press(.showMenu)), (#"{"_tag":"press","at":4,"to":"hi"}"#, .set(.text("hi"))),
            (#"{"_tag":"press","at":4,"range":{"location":2,"length":5}}"#, .select(.characters(2..<7))),
            (#"{"_tag":"press","at":4,"range":{"location":2,"length":5},"to":"hi"}"#, .replace(.characters(2..<7), with: "hi"))
        ] as [(String, ActionStep.Action)]) func aPressSetsSelectsOrReplacesByWhatItStates(text: String, action: ActionStep.Action) throws
    { expectNoDifference(String(customDumping: try read(ActionStep.self, text).action), String(customDumping: action)) }

    @Test func aStepActsOnAControlByItsNumberOrByTheReferenceAQueryAnswered() throws {
        let named: [ElementReference] = [.control(4), .bound(ElementReference.Slot(session: UUID(), slot: 3))]
        let targets: [ElementReference?] = try named.map { reference in try read(ActionStep.self, #"{"_tag":"press","at":\#(written(reference))}"#).target }
        expectNoDifference(targets, named)
    }

    @Test(arguments: [#"{"_tag":"press","at":4,"action":"AXRaise"}"#, #"{"_tag":"press","at":4,"range":{"location":2,"length":5},"to":7}"#, #"{"_tag":"hold","modifiers":[],"hold":100}"#])
    func refusesAStepThatTakesFocusReplacesWithNoTextOrHoldsNothing(text: String) { #expect(throws: DecodingError.self) { try read(ActionStep.self, text) } }

    @Test func aRecordingLastsTheMillisecondsItStates() throws {
        let length: Duration? =
            switch try read(Capture.Mode.self, #"{"_tag":"recording","keyFrameLimit":4,"duration":1500}"#) {
            case .recording(_, let duration, _): duration.duration
            case .still: nil
            }
        expectNoDifference(length, .milliseconds(1500))
    }

    @Test(arguments: [
        (#"{"_tag":"files","urls":["file:///Users/jane/a.png"]}"#, Automation::Pasteboard.Content.files(urls: [URL(filePath: "/Users/jane/a.png", directoryHint: .notDirectory)])),
        (#"{"_tag":"image","data":"AQIDBA=="}"#, .image(data: Data([1, 2, 3, 4]))), (#"{"_tag":"styled","html":"<b>copied</b>","value":"copied"}"#, .styled(value: "copied", html: "<b>copied</b>"))
    ]) func readsAndWritesContentOfTheClipboardAlike(text: String, content: Automation::Pasteboard.Content) throws {
        let step = try read(ActionStep.self, #"{"_tag":"press","at":4,"to":\#(text)}"#)
        let copied: Automation::Pasteboard.Content? =
            switch step.action {
            case .copy(let content): content
            default: nil
            }
        expectNoDifference(copied, content)
        expectNoDifference(try written(content), text)
        #expect(throws: DecodingError.self) { try read(ActionStep.self, #"{"_tag":"press","at":4,"to":\#(text),"range":"copied"}"#) }
    }

    @Test(arguments: try RecordedMessages.recorded.get().lines) func decodesRPCRequestsIncludingOmittedAndNullSubscriptionParameters(raw: String) async throws {
        let (decoded, request) = AsyncStream<AutomationRequest>.makeStream()
        try await Server(on: .messages([Data(raw.utf8)].async, write: { _ in }), onDrop: { failure in Issue.record(failure) }) { (received: AutomationRequest) in
            request.yield(received)
            return .value(nil)
        }.run()
        request.finish()
        assertDecodedRequest(try JSONDecoder().decode(Named.self, from: Data(raw.utf8)).method, try #require(await decoded.first { _ in true }, "\(raw) did not decode"))
    }

    // --- [RESPONSES]

    @Test func writesRoutesActivationsAndPasteboardContentWithCaseAsTag() throws {
        expectNoDifference(try written([InputRoute.window(number: 41), .focused(number: 7)]), #"[{"_tag":"window","number":41},{"_tag":"focused","number":7}]"#)
        expectNoDifference(try written([ApplicationSession.ActivationState.foreground, .background]), #"[{"_tag":"foreground"},{"_tag":"background"}]"#)
        expectNoDifference(try written([Automation::Pasteboard.Content.text(value: "copied"), .withheld]), #"[{"_tag":"text","value":"copied"},{"_tag":"withheld"}]"#)
    }

    @Test(
        arguments: [
            (nil, nil, [.accessibility, .window, .focused]), (nil, .window, [.accessibility, .window]), (.source, .accessibility, [.source, .accessibility]), (.window, .window, [.window]),
            (.focused, .window, [])
        ] as [(InputRoute.Kind?, InputRoute.Kind?, [InputRoute.Kind])]) func triesNoRouteOutsideTheOnesAllowed(first: InputRoute.Kind?, last: InputRoute.Kind?, routes: [InputRoute.Kind])
    { expectNoDifference(Array(InputRoute.Kind.allowed(from: first, through: last)), routes) }

    @Test func writesEachInstanceChangeWithLabelsBesideTag() throws {
        let changes: [InstanceEvent.Change] = [
            .hidden(hidden: true), .started(identifier: nil, name: "Finder", url: nil), .status(status: .unresponsive(thread: .sleeping, source: .accessibility)), .status(status: .launching),
            .prompting(container: 4, kind: .dialog, title: "Save", text: ["Save changes?"], answers: [], default: 7, cancel: 8, close: nil, secure: nil, activation: nil),
            .announced(text: "Exported", priority: .high)
        ]
        expectNoDifference(
            try written(changes),
            #"[{"_tag":"hidden","hidden":true},{"_tag":"started","name":"Finder"},{"_tag":"status","status":{"_tag":"unresponsive","source":"accessibility","thread":"sleeping"}},{"_tag":"status","status":{"_tag":"launching"}},{"_tag":"prompting","answers":[],"cancel":8,"container":4,"default":7,"kind":"dialog","text":["Save changes?"],"title":"Save"},{"_tag":"announced","priority":"high","text":"Exported"}]"#
        )
    }

    @Test func writesEachInstanceEventAsTheClientReadsIt() throws {
        let process = try #require(ProcessInstance(rawValue: "42@1700000000"))
        let events: [InstanceEvent] = changes.enumerated().map { index, change in InstanceEvent(instance: process, sequence: index + 1, at: WireFixture.date, change: change) }
        let recorded: [JSONValue] = try RecordedMessages.recorded.get().pushes.filter { push in push["_tag"] == .string("changed") }.compactMap { push in push["read"] }
        expectNoDifference(try JSONDecoder().decode([JSONValue].self, from: JSONEncoder.wire.encode(events)), Array(recorded.prefix(events.count)))
    }

    @Test(.timeLimit(.minutes(1))) func writesSubscriptionItemsInWireOrderAndFinishesWithNull() async throws {
        let (requests, request) = AsyncStream<Data>.makeStream()
        let (replies, reply) = AsyncStream<Data>.makeStream()
        async let serving: Void = { () async throws in
            defer { reply.finish() }
            try await Server(
                on: .messages(requests, write: { message in reply.yield(message) }), onDrop: { failure in Issue.record(failure) },
                { (request: AutomationRequest) in
                    switch request {
                    case .subscribe:
                        return .stream(
                            batches: ([
                                [
                                    LoginSession(onConsole: true, locked: false, asleep: false, secureInput: .init(frontmostWhenEnabled: 4242)),
                                    LoginSession(onConsole: false, locked: true, asleep: false)
                                ]
                            ] as [[any Encodable & Sendable]]).async)
                    default:
                        Issue.record("Expected a subscription, received \(request)")
                        return .value(nil)
                    }
                }
            ).run()
        }()
        defer { request.finish() }
        let subscribe = #"{"jsonrpc":"2.0","id":"sub-1","method":"subscribe"}"#
        let acknowledge = #"{"jsonrpc":"2.0","method":"@effect/rpc/Ack","params":{"requestId":"sub-1"}}"#
        request.yield(Data(subscribe.utf8))
        let chunkFrame = try #require(await replies.first { _ in true }, "Expected a subscription chunk")
        request.yield(Data(acknowledge.utf8))
        let completionFrame = try #require(await replies.first { _ in true }, "Expected the subscription to complete after acknowledgement")
        request.finish()
        try await serving
        let frames = [chunkFrame, completionFrame] + (await Array(replies))
        let expected = [
            #"""
            {"jsonrpc":"2.0","id":"sub-1","chunk":true,"result":[
              {"onConsole":true,"locked":false,"asleep":false,"secureInput":{"frontmostWhenEnabled":4242}},
              {"onConsole":false,"locked":true,"asleep":false}
            ]}
            """#, #"{"jsonrpc":"2.0","id":"sub-1","result":null}"#
        ]
        let decoder = JSONDecoder()
        expectNoDifference(try frames.map { try decoder.decode(JSONValue.self, from: $0) }, try expected.map { try decoder.decode(JSONValue.self, from: Data($0.utf8)) })
    }

    // --- [FAILURES]

    @Test func preservesUndeliveredRouteFailuresInAttemptOrder() throws {
        let attempts: [ActionStep.StepOutcome.Attempt] = [.init(route: .window, failure: .covered(by: "Dock")), .init(route: .focused, failure: .refused)]
        let error = AutomationError.undelivered(routes: attempts)
        expectNoDifference((error as NSError).userInfo[NSMultipleUnderlyingErrorsKey] as? [AutomationError], attempts.map(\.failure))
        let expected: JSONValue = .object([
            "_tag": .string("AutomationError"), "reason": .string("undelivered"), "values": .array([.string("window covered Dock, focused refused")]),
            "message": .string("undelivered window covered Dock, focused refused"),
            "cause": .object(["_tag": .string("AutomationError"), "reason": .string("covered"), "values": .array([.string("Dock")]), "message": .string("covered Dock")])
        ])
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        expectNoDifference(try decoder.decode(JSONValue.self, from: encoder.encode(error)), expected)
        expectNoDifference(try decoder.decode(JSONValue.self, from: encoder.encode(EncodedError(error))), expected)
    }

    @Test func aFailedSearchReachesTheClientAsTheSearchErrorItReads() throws {
        let searches = [
            SearchError(subject: "window", reason: .missing, query: "Prefs", candidates: ["Document", "Inspector"]),
            SearchError(subject: "button", reason: .ambiguous, query: "Save", candidates: ["Save", "Save As"])
        ]
        let recorded = try RecordedMessages.recorded.get().failures.filter { failure in failure["_tag"] == .string("SearchError") }
        let wrapped = searches.map { search in EncodedError(AutomationError.unmatched(search)) }
        expectNoDifference(try JSONDecoder().decode([[String: JSONValue]].self, from: JSONEncoder().encode(wrapped)), recorded)
    }

    @Test func encodesOrderedAutomationFailuresAndProtocolScalars() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let refused = AutomationError.refused
        let absent = AutomationError.absent
        let expectedRefused: JSONValue = .object(["_tag": .string("AutomationError"), "reason": .string("refused"), "message": .string("refused"), "values": .array([])])
        let expectedAbsent: JSONValue = .object(["_tag": .string("AutomationError"), "reason": .string("absent"), "message": .string("absent"), "values": .array([])])

        let multiple = MultiCauseError(causes: [refused, absent])
        let fields = try decoder.decode([String: JSONValue].self, from: encoder.encode(EncodedError(multiple)))
        expectNoDifference(fields["cause"], expectedRefused)

        let resultOk = try decoder.decode(JSONValue.self, from: encoder.encode(EncodedResult(Result<Int, AutomationError>.success(7))))
        expectNoDifference(resultOk, .integer(7))
        let errBox = try decoder.decode(JSONValue.self, from: encoder.encode(EncodedResult(Result<Int, AutomationError>.failure(absent))))
        expectNoDifference(errBox, .object(["$error": expectedAbsent]))

        let encodedAE = try decoder.decode(JSONValue.self, from: encoder.encode(AppleEventValue.date(Date(WireFixture.appleEventDate, strategy: .iso8601))))
        let expectedAE: JSONValue = .object(["_tag": .string("date"), "date": .string(WireFixture.appleEventDate)])
        expectNoDifference(encodedAE, expectedAE)
    }
}
