internal import AccessibilityControl
internal import AppKit
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Encoding
internal import Foundation
internal import Search
internal import TestSupport
internal import Testing

@testable internal import Automation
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
    case ("subscribe", .subscribe), ("installations", .installations(name: "Finder")), ("installation", .installation), ("pasteboard", .pasteboard(content: true)), ("watch", .watch(_, mode: .active)),
        ("release", .release), ("interface", .interface(_, scope: .rows(ref: 3, from: 0, count: 25), known: .some)), ("installationsOpening", .installationsOpening), ("activate", .activate),
        ("dictionary", .dictionary), ("screen", .screen(longestSide: .some)), ("capture", .capture(_, .region, longestSide: .some, mode: .still)),
        ("capture", .capture(_, .element(ref: .control(9)), longestSide: nil, mode: .recording)):
        break
    case ("intern", .intern(_, locators: let locators)): expectNoDifference(locators.count, 2)
    case ("launch", .launch(_, documents: let documents, _, _, new: true, _)): expectNoDifference(documents.count, 1)
    case ("act", .act(_, steps: _, record: .some, observe: let observe?, through: .window, batch: .independent)): expectNoDifference(observe, [.files, .pixels])
    case ("quit", .quit(_, mode: .discarding, within: let limit?)): expectNoDifference(limit.duration, .seconds(5))
    case ("execute", .execute(_, arguments: let arguments)): expectNoDifference(arguments["flag"]?.bool, true)
    case ("scale", .scale(image: let bytes, longestSide: let side)):
        expectNoDifference(bytes, Data([1, 2, 3, 4]))
        expectNoDifference(side.rawValue, 512)
    case ("diagnostics", .diagnostics(application: .some, folders: let folders, since: .some, limit: 25, find: "timeout")): expectNoDifference(folders.count, 1)
    default: Issue.record("Unexpected decoded request \(method) -> \(request)")
    }
}

// --- [FIXTURES] ------------------------------------------------------------------------

private struct RecordedMessages: Decodable {
    static let recorded = Result { try JSONDecoder().decode(Self.self, from: Data(contentsOf: try #require(Bundle.module.url(forResource: "server-messages", withExtension: "json")))) }

    let requests: [[String: JSONValue]]
    let pushes: [[String: JSONValue]]
    let failures: [[String: JSONValue]]
}

private let eventDate = Date(timeIntervalSince1970: 1_775_046_896.789)

private let changes: [InstanceEvent.Change] = [
    .started(identifier: "com.apple.TextEdit", name: "TextEdit", url: URL(filePath: "/System/Applications/TextEdit.app", directoryHint: .notDirectory)),
    .opened(container: 1, kind: .dialog, title: "Save", text: ["Save changes?"], buttons: [.init(ref: 2, label: "Save")]), .closed(container: 1, kind: .dialog, title: "Save", front: "win:0"),
    .prompting(
        container: 1, kind: .prompt, title: "Password", text: ["Enter password"], answers: [.init(ref: 2, label: "Unlock")], default: 2, cancel: 3, close: 4, secure: .init(ref: 5, label: "Password"),
        activation: .foreground), .consenting(granted: true), .focused(control: 2, kind: .text), .value(control: 2, kind: .text, value: .text(value: "hello")),
    .selection(control: 3, kind: .choice, evidence: .marked), .hidden(hidden: true), .status(status: .responding), .announced(text: "Saved", priority: .high),
    .reported(report: CrashReport(url: URL(filePath: "/Library/Logs/DiagnosticReports/TextEdit.ips", directoryHint: .notDirectory), kind: .spin, date: eventDate, pid: 42)),
    .sampled(report: URL(filePath: "/tmp/sample.txt", directoryHint: .notDirectory))
]

// --- [TESTS] ---------------------------------------------------------------------------

struct ProtocolTests {

    // --- [REQUESTS]

    @Test func readsEachScopeTypeScriptWritesByTag() throws {
        let scopes = try read(
            [InterfaceTree.ReadScope].self,
            #"[{"_tag":"application"},{"_tag":"container","ref":4},{"_tag":"menu","ref":6},{"_tag":"rows","ref":8,"from":20,"count":10},{"_tag":"text","ref":5},{"_tag":"menus"}]"#)
        #expect(diff(scopes, [.application, .container(ref: 4), .menu(ref: 6), .rows(ref: 8, from: 20, count: 10), .text(ref: 5), .menus]) == nil)
    }

    @Test func readsEachCaptureSourceTypeScriptWritesByTag() throws {
        expectNoDifference(
            try read([Capture.Source].self, #"[{"_tag":"windows","numbers":[12,13]},{"_tag":"element","ref":5},{"_tag":"region","frame":[[10,20],[300,200]]}]"#),
            [.windows(numbers: [12, 13]), .element(ref: .control(5)), .region(frame: CGRect(x: 10, y: 20, width: 300, height: 200))])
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
    {
        let step = try read(ActionStep.self, text)
        expectNoDifference(step.target, .control(4))
        expectNoDifference(try JSONValue(encoding: step.target), .integer(4))
        #expect(diff(step.action, action) == nil)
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
        #expect(diff(step.action, .copy(content)) == nil)
        expectNoDifference(try written(content), text)
        #expect(throws: DecodingError.self) { try read(ActionStep.self, #"{"_tag":"press","at":4,"to":\#(text),"range":"copied"}"#) }
    }

    @Test(arguments: try RecordedMessages.recorded.get().requests + [["method": .string("subscribe")]]) func decodesRPCRequestsIncludingOmittedAndNullSubscriptionParameters(
        raw: [String: JSONValue]
    ) async throws {
        let method = try #require(raw["method"]?.string)
        let message = try JSONEncoder.wire.encode(Message.call(id: .string("recorded"), method: method, params: raw["params"]))
        try await confirmation("Decoded \(method)") { decoded in
            try await Server(on: .messages([message].async, write: { _ in }), onDrop: { failure in Issue.record(failure) }) { (request: AutomationRequest) in
                decoded()
                assertDecodedRequest(method, request)
                return .value(nil)
            }.run()
        }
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
        let events: [InstanceEvent] = changes.enumerated().map { index, change in InstanceEvent(instance: process, sequence: index + 1, at: eventDate, change: change) }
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
        expectNoDifference(try JSONValue(encoding: error), expected)
        expectNoDifference(try JSONValue(encoding: EncodedError(error)), expected)
    }

    @Test func aFailedSearchReachesTheClientAsTheSearchErrorItReads() throws {
        let searches = [
            SearchError(subject: "window", reason: .missing, query: "Prefs", candidates: ["Document", "Inspector"]),
            SearchError(subject: "button", reason: .ambiguous, query: "Save", candidates: ["Save", "Save As"])
        ]
        let recorded = try RecordedMessages.recorded.get().failures.filter { failure in failure["_tag"] == .string("SearchError") }
        let wrapped = searches.map { search in EncodedError(AutomationError.unmatched(search)) }
        expectNoDifference(try JSONValue(encoding: wrapped), .array(recorded.map(JSONValue.object)))
    }

    @Test func encodesOrderedAutomationFailuresAndProtocolScalars() throws {
        let refused = AutomationError.refused
        let absent = AutomationError.absent
        let expectedRefused: JSONValue = .object(["_tag": .string("AutomationError"), "reason": .string("refused"), "message": .string("refused"), "values": .array([])])
        let expectedAbsent: JSONValue = .object(["_tag": .string("AutomationError"), "reason": .string("absent"), "message": .string("absent"), "values": .array([])])

        let multiple = MultiCauseError(causes: [refused, absent])
        expectNoDifference(try JSONValue(encoding: EncodedError(multiple))["cause"], expectedRefused)
        expectNoDifference(try JSONValue(encoding: EncodedResult(Result<Int, AutomationError>.success(7))), .integer(7))
        expectNoDifference(try JSONValue(encoding: EncodedResult(Result<Int, AutomationError>.failure(absent))), .object(["$error": expectedAbsent]))
        expectNoDifference(try JSONValue(encoding: AppleEventValue.date(eventDate)), .object(["_tag": .string("date"), "date": .string("2026-04-01T12:34:56.789Z")]))
    }
}
