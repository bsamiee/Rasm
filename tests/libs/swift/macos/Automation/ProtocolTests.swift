internal import AppKit
internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Encoding
internal import Foundation
internal import Host
internal import Keyboard
internal import Processes
internal import Search
internal import System
internal import Tagged
internal import TestSupport
internal import Testing
internal import UniformTypeIdentifiers
internal import WindowServer

@testable internal import Applications
@testable internal import Automation
@testable internal import Desktop
@testable internal import Hosting
@testable internal import JSONRPC

// --- [OPERATIONS] ----------------------------------------------------------------------

private func written(_ value: some Encodable) throws -> String? {
    let encoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes])
    return String(data: try encoder.encode(value), encoding: .utf8)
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
    case ("act", .act(_, steps: let steps, record: .some, observe: let observe?, through: .window, batch: .independent)):
        expectNoDifference(steps.count, 4)
        expectNoDifference(observe, [.files, .pixels])
    case ("activate", .activate): break
    case ("quit", .quit(_, mode: .discarding)): break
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

private struct NonFiniteSample: Encodable {
    let nanDouble: Double
    let posInf: Double
    let negInf: Double
    let nanFloat: Float
    let zero: Double
}

private enum WireFixture {
    static let requests: [String] = [
        #"{"jsonrpc":"2.0","id":"req-01","method":"subscribe"}"#, #"{"jsonrpc":"2.0","id":"req-02","method":"subscribe","params":null}"#,
        #"{"jsonrpc":"2.0","id":"req-03","method":"installations","params":{"name":"Finder"}}"#,
        #"{"jsonrpc":"2.0","id":"req-04","method":"installation","params":{"url":"file:///System/Applications/TextEdit.app"}}"#,
        #"{"jsonrpc":"2.0","id":"req-05","method":"pasteboard","params":{"content":true}}"#, #"{"jsonrpc":"2.0","id":"req-06","method":"watch","params":{"instance":"42@1700000000","mode":"active"}}"#,
        #"{"jsonrpc":"2.0","id":"req-07","method":"release","params":{"instance":"42@1700000000"}}"#,
        #"{"jsonrpc":"2.0","id":"req-08","method":"interface","params":{"instance":"42@1700000000","scope":{"_tag":"rows","ref":3,"from":0,"count":25},"known":{"build":"2026.1","containers":["win:0/toolbar:0"],"labels":["Save"]}}}"#,
        #"{"jsonrpc":"2.0","id":"req-09","method":"intern","params":{"instance":"42@1700000000","locators":["[{\"key\":{\"identifier\":{\"value\":\"toolbar\"}},\"role\":\"AXWindow\"}]","[{\"key\":{\"label\":{\"value\":\"saveas\"}},\"role\":\"AXMenuItem\"}]"]}}"#,
        #"{"jsonrpc":"2.0","id":"req-10","method":"installationsOpening","params":{"document":"file:///tmp/notes.txt"}}"#,
        #"{"jsonrpc":"2.0","id":"req-11","method":"launch","params":{"url":"file:///System/Applications/TextEdit.app","documents":["file:///tmp/notes.txt"],"arguments":["--clean"],"environment":{"LANG":"en_US.UTF-8"},"new":true,"opening":{"mode":"readOnly"}}}"#,
        #"{"jsonrpc":"2.0","id":"req-12","method":"act","params":{"instance":"42@1700000000","steps":[{"_tag":"key","key":"k","modifiers":["command"],"hold":120,"count":1,"from":"accessibility"},{"_tag":"pointer","pointer":[12.5,48.0,0.75,0.1,-0.2],"path":[[20.0,50.0,0.5,0.0,0.0]],"button":"left","modifiers":[],"windows":[101],"from":"window"},{"_tag":"press","at":7,"action":"AXPress","to":"Updated","range":{"location":0,"length":4},"from":"accessibility"},{"_tag":"hold","modifiers":["shift"],"hold":250}],"record":{"source":{"_tag":"windows","numbers":[101]},"longestSide":1280,"keyFrameLimit":4},"observe":["files","pixels"],"through":"window","batch":"independent"}}"#,
        #"{"jsonrpc":"2.0","id":"req-13","method":"activate","params":{"instance":"42@1700000000"}}"#,
        #"{"jsonrpc":"2.0","id":"req-14","method":"quit","params":{"instance":"42@1700000000","mode":"discarding"}}"#,
        #"{"jsonrpc":"2.0","id":"req-15","method":"dictionary","params":{"url":"file:///System/Applications/Finder.app"}}"#,
        #"{"jsonrpc":"2.0","id":"req-16","method":"execute","params":{"instance":"42@1700000000","arguments":{"direct":{"_tag":"date","date":"2026-04-01T12:34:56.789Z"},"flag":true,"target":{"_tag":"file","url":"file:///tmp/notes.txt"}}}}"#,
        #"{"jsonrpc":"2.0","id":"req-17","method":"capture","params":{"instance":"42@1700000000","source":{"_tag":"region","frame":[[0,0],[1920,1080]]},"longestSide":1440,"mode":{"_tag":"still","annotations":[{"frame":[[10,20],[100,40]],"label":"Submit"}],"text":true}}}"#,
        #"{"jsonrpc":"2.0","id":"req-18","method":"capture","params":{"instance":"42@1700000000","source":{"_tag":"element","ref":9},"mode":{"_tag":"recording","keyFrameLimit":6,"duration":1500,"movie":"file:///tmp/capture.mov"}}}"#,
        #"{"jsonrpc":"2.0","id":"req-19","method":"screen","params":{"longestSide":1024}}"#, #"{"jsonrpc":"2.0","id":"req-20","method":"scale","params":{"image":"AQIDBA==","longestSide":512}}"#,
        #"{"jsonrpc":"2.0","id":"req-21","method":"diagnostics","params":{"application":{"url":"file:///System/Applications/TextEdit.app","instance":"42@1700000000"},"folders":[{"url":"file:///var/log/app","glob":"*.log"}],"since":5000,"limit":25,"find":"timeout"}}"#
    ]

    static let ambiguousSearchJSON =
        #"{"_tag":"SearchError","reason":{"_tag":"Ambiguous"},"subject":"button","query":"Save","#
        + #""candidates":["Save","Save As"],"message":"Multiple button matching Save, nearest: Save and Save As"}"#
    static let appleEventDate = "2026-04-01T12:34:56.789Z"
    static let logLineFile = "file:///tmp/app.log"
    static let logLineText = #"{"timestamp":"2026-04-01T12:34:56.789Z","msg":"ok"}"#
}

private func buildInstanceChanges(sampleURL: URL, window: InstanceState.Window, report: CrashReport, termination: InstanceState.Termination) -> [InstanceEvent.Change] {
    let lifecycle: [InstanceEvent.Change] = [
        .started(identifier: "com.apple.TextEdit", name: "TextEdit", url: sampleURL), .opened(container: 1, kind: .dialog, title: "Save", text: ["Save?"], buttons: [.init(ref: 2, label: "Save")]),
        .closed(container: 1, kind: .dialog, title: "Save", front: "win:0"),
        .prompting(
            container: 1, kind: .prompt, title: "Unlock", text: ["Password"], answers: [.init(ref: 2, label: "OK")], default: 2, cancel: 3, close: 4, secure: .init(ref: 5, label: "Password"),
            activation: .foreground), .consenting(granted: true)
    ]
    let controls: [InstanceEvent.Change] = [
        .focused(control: 2, kind: .text), .value(control: 2, kind: .text, value: .text(value: "hello")), .selection(control: 3, kind: .choice, evidence: .marked), .title(control: 4),
        .expanded(control: 5), .moved(container: 1, kind: .window, frame: CGRect(x: 0, y: 0, width: 200, height: 100)), .window(change: .moved, window: window), .frontmost(active: true),
        .hidden(hidden: true), .status(status: .responding)
    ]
    let feedback: [InstanceEvent.Change] = [
        .announced(text: "Saved", priority: .low), .announced(text: "Saved", priority: .medium), .announced(text: "Saved", priority: .high), .reported(report: report), .sampled(report: sampleURL),
        .exited(termination: termination)
    ]
    return lifecycle + controls + feedback
}

private func buildAutomationReasons(searchMissing: SearchError) -> [AutomationError.Reason] {
    let core: [AutomationError.Reason] = [
        .alreadyRunning, .outsideClaim, .unanswered, .unansweredMayHaveRun, .notOpen(nearest: NearestContainer(kind: .window, title: "Notes")), .disabled, .secureField, .readBack(.text("actual")),
        .noChangeSeen, .refused, .undelivered(routes: [.init(route: .focused, failure: .init(.refused))])
    ]
    let interaction: [AutomationError.Reason] = [
        .covered(by: "Modal"), .closedToCapture, .invalidValue(.text("bad")), .pastReplyDeadline(.seconds(5)), .frontListHeld(entries: 3), .outsideWindow, .absent, .noBackingStore, .startsWindowDrag,
        .hardwareButtonHeld, .foregroundRequired
    ]
    let display: [AutomationError.Reason] = [
        .spansDisplays, .outsideDisplays, .noEncoder(URL(filePath: "/tmp/capture.mov"), supportedTypes: [.quickTimeMovie]), .notOnConsole, .screenLocked, .displayAsleep,
        .accessibility(AccessibilityStatus(.failure)), .windowServer(GraphicsStatus(CGError(rawValue: 1000) ?? .failure))
    ]
    let nested: [AutomationError.Reason] = [
        .event(ApplicationError(.undeclared)), .process(ProcessError(.cancelled)), .attempts([AutomationError(.absent)]), .system(.permissionDenied),
        .foundation(NSError(domain: NSCocoaErrorDomain, code: 1)), .cancelled, .unmatched(searchMissing)
    ]
    return core + interaction + display + nested
}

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

    @Test func decodesActionStepPressWithObjectTextRangeAndCaptureModeDefaults() throws {
        let step = try read(ActionStep.self, #"{"_tag":"press","at":4,"range":{"location":2,"length":5},"to":"hi"}"#)
        let replacedExactRange =
            switch step.action {
            case .replace(ref: 4, range: .characters(2..<7), text: "hi"): true
            default: false
            }
        try #require(replacedExactRange, "Unexpected action \(step.action)")
        let still = try read(Capture.Mode.self, #"{"_tag":"still","annotations":[]}"#)
        switch still {
        case .still(let annotations, text: nil): #expect(annotations.isEmpty)
        case .still, .recording:
            Issue.record("Unexpected capture mode \(still)")
            return
        }
        let recording = try read(Capture.Mode.self, #"{"_tag":"recording","keyFrameLimit":4,"duration":1500}"#)
        switch recording {
        case .recording(let limit, let duration, nil):
            expectNoDifference(limit.rawValue, 4)
            expectNoDifference(duration.duration, .milliseconds(1500))
        case .recording, .still:
            Issue.record("Unexpected capture mode \(recording)")
            return
        }
        #expect(throws: DecodingError.self) { try read(ActionStep.self, #"{"_tag":"press","at":4,"action":"AXRaise"}"#) }
        #expect(throws: DecodingError.self) { try read(ActionStep.self, #"{"_tag":"hold","modifiers":[],"hold":100}"#) }
    }

    @Test func decodesRPCRequestsIncludingOmittedAndNullSubscriptionParameters() throws {
        let decoder = JSONDecoder()
        try WireFixture.requests.forEach { raw in
            let incoming = try JSONLines.decode(Incoming<AutomationRequest>.self, from: Data((raw + "\n").utf8), using: decoder)
            switch incoming {
            case .call(_, let method, _, .success(let request)): assertDecodedRequest(method, request)
            default: Issue.record("Expected valid Incoming.call for \(raw)")
            }
        }
    }

    // --- [RESPONSES]

    @Test func writesRoutesActivationsAndPasteboardContentWithCaseAsTag() throws {
        expectNoDifference(try written([InputRoute.window(number: 41), .focused(number: 7)]), #"[{"_tag":"window","number":41},{"_tag":"focused","number":7}]"#)
        expectNoDifference(try written([ApplicationSession.ActivationState.foreground, .background]), #"[{"_tag":"foreground"},{"_tag":"background"}]"#)
        expectNoDifference(try written([Pasteboard.Content.text(value: "copied"), .withheld]), #"[{"_tag":"text","value":"copied"},{"_tag":"withheld"}]"#)
        expectNoDifference(Array(InputRoute.Kind.allowed(from: nil, through: nil)), [.accessibility, .window, .focused])
        expectNoDifference(Array(InputRoute.Kind.allowed(from: nil, through: .window)), [.accessibility, .window])
        expectNoDifference(Array(InputRoute.Kind.allowed(from: .focused, through: .window)), [])
    }

    @Test func writesEachInstanceChangeWithLabelsBesideTag() throws {
        let changes: [InstanceEvent.Change] = [
            .frontmost(active: false), .hidden(hidden: true), .started(identifier: nil, name: "Finder", url: nil), .status(status: .unresponsive(thread: .sleeping, source: .accessibility)),
            .status(status: .launching), .prompting(container: 4, kind: .dialog, title: "Save", text: ["Save changes?"], answers: [], default: 7, cancel: 8, close: nil, secure: nil, activation: nil),
            .announced(text: "Exported", priority: .high)
        ]
        expectNoDifference(
            try written(changes),
            #"[{"_tag":"frontmost","active":false},{"_tag":"hidden","hidden":true},{"_tag":"started","name":"Finder"},{"_tag":"status","status":{"_tag":"unresponsive","source":"accessibility","thread":"sleeping"}},{"_tag":"status","status":{"_tag":"launching"}},{"_tag":"prompting","answers":[],"cancel":8,"container":4,"default":7,"kind":"dialog","text":["Save changes?"],"title":"Save"},{"_tag":"announced","priority":"high","text":"Exported"}]"#
        )
    }

    @Test(.temporaryFolder) func encodesAllInstanceEventChangesIncludingPriorities() throws {
        let process = try #require(ProcessInstance(rawValue: "42@1735689600250000"))
        let date = Date(timeIntervalSince1970: 1_775_046_896.789)
        let sampleURL = URL(filePath: "/tmp/sample.txt")
        let window = InstanceState.Window(owner: 501, number: 43, frame: CGRect(x: 0, y: 0, width: 100, height: 100), layer: 0, onScreen: true, presented: true)
        let directory = try TemporaryFolder.current.url
        let reportURL = directory.appending(component: "protocol.ips")
        let executable = "/Applications/Worker.app/Contents/MacOS/Worker"
        let bundleID = "com.example.worker"
        try CrashReportFixture.write(
            to: reportURL, pid: process.pid, captured: "2025-01-01 00:00:01.1250 +0000", launched: "2025-01-01 00:00:00.2500 +0000", executable: executable, bundleIdentifier: bundleID,
            generated: "2025-01-01 00:00:04.00 +0000")
        let report = try #require(try CrashReport(reportURL))
        let termination = InstanceState.Termination(exit: .statusWithheld(detail: [.memory]), report: .pending)
        let changes: [InstanceEvent.Change] = buildInstanceChanges(sampleURL: sampleURL, window: window, report: report, termination: termination)
        let events = changes.map { change in InstanceEvent(instance: process, sequence: 1, at: date, change: change) }
        let encoder = JSONEncoder(outputFormatting: .withoutEscapingSlashes, dateEncodingStrategy: .fractionalISO8601)
        let decoder = JSONDecoder()
        let encoded = try events.map { event in try decoder.decode([String: JSONValue].self, from: encoder.encode(event)) }
        let localOnly: [JSONValue] = zip(events, encoded).compactMap { event, fields in
            switch fields["change"] {
            case .object(let change) where !event.isPushed: change["_tag"]
            default: nil
            }
        }
        expectNoDifference(localOnly, [.string("title"), .string("expanded"), .string("moved"), .string("window"), .string("frontmost")])
        let pushed: [[String: JSONValue]] = zip(events, encoded).compactMap { event, fields in
            switch fields["change"] {
            case .object(let change) where event.isPushed: change
            default: nil
            }
        }
        let announcedPriorities = pushed.filter { $0["_tag"] == .string("announced") }.compactMap { $0["priority"] }
        expectNoDifference(announcedPriorities, [.string("low"), .string("medium"), .string("high")])
        let notification = try #require(pushed.first { $0["_tag"] == .string("reported") })
        let object: [String: JSONValue]? =
            switch notification["report"] {
            case .object(let fields)?: fields
            default: nil
            }
        let fields = try #require(object, "Expected a crash report object")
        expectNoDifference(fields["kind"], .string("crash"))
        expectNoDifference(fields["pid"], .integer(42))
        expectNoDifference(fields["executable"], .string(executable))
        expectNoDifference(fields["bundleIdentifier"], .string(bundleID))
        expectNoDifference(fields["date"], .string("2025-01-01T00:00:01.125Z"))
        expectNoDifference(fields["launched"], .string("2025-01-01T00:00:00.250Z"))
    }

    @Test(.timeLimit(.minutes(1))) func writesSubscriptionItemsInWireOrderAndFinishesWithNull() async throws {
        let (requests, request) = AsyncStream<Data>.makeStream()
        let (replies, reply) = AsyncStream<Data>.makeStream()
        async let serving: Void = { () async throws in
            defer { reply.finish() }
            try await Server.serve(
                reading: requests, writing: { line in reply.yield(line) }, onDrop: { failure in Issue.record(failure) },
                { (request: AutomationRequest) in
                    switch request {
                    case .subscribe:
                        return .chunks(
                            [[LoginSession(onConsole: true, locked: false, asleep: false, secureInput: true), LoginSession(onConsole: false, locked: true, asleep: false, secureInput: false)]].async)
                    default:
                        Issue.record("Expected a subscription, received \(request)")
                        return .value(nil)
                    }
                })
        }()
        defer { request.finish() }
        let subscribe = #"{"jsonrpc":"2.0","id":"sub-1","method":"subscribe"}"#
        let acknowledge = #"{"jsonrpc":"2.0","method":"@effect/rpc/Ack","params":{"requestId":"sub-1"}}"#
        request.yield(Data((subscribe + "\n").utf8))
        let chunkFrame = try #require(await replies.first { _ in true }, "Expected a subscription chunk")
        request.yield(Data((acknowledge + "\n").utf8))
        let completionFrame = try #require(await replies.first { _ in true }, "Expected the subscription to complete after acknowledgement")
        request.finish()
        try await serving
        let newline = UInt8(ascii: "\n")
        let frames = [chunkFrame, completionFrame] + (await Array(replies))
        frames.forEach { frame in #expect(frame.last == newline && !frame.dropLast().contains(newline)) }
        let expected = [
            #"""
            {"jsonrpc":"2.0","id":"sub-1","chunk":true,"result":[
              {"onConsole":true,"locked":false,"asleep":false,"secureInput":true},
              {"onConsole":false,"locked":true,"asleep":false,"secureInput":false}
            ]}
            """#, #"{"jsonrpc":"2.0","id":"sub-1","result":null}"#
        ]
        let decoder = JSONDecoder()
        expectNoDifference(try frames.map { try decoder.decode(JSONValue.self, from: $0) }, try expected.map { try decoder.decode(JSONValue.self, from: Data($0.utf8)) })
    }

    // --- [FAILURES]

    @Test func preservesUndeliveredRouteFailuresInAttemptOrder() throws {
        let attempts: [ActionStep.StepOutcome.Attempt] = [.init(route: .window, failure: .init(.covered(by: "Dock"))), .init(route: .focused, failure: .init(.refused))]
        let error = AutomationError(.undelivered(routes: attempts))
        expectNoDifference((error as NSError).userInfo[NSMultipleUnderlyingErrorsKey] as? [AutomationError], attempts.map(\.failure))
        let expected: JSONValue = .object([
            "_tag": .string("AutomationError"), "reason": .string("undelivered"), "values": .array([.string("window covered Dock, focused refused")]),
            "message": .string("undelivered window covered Dock, focused refused")
        ])
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        expectNoDifference(try decoder.decode(JSONValue.self, from: encoder.encode(error)), expected)
        expectNoDifference(try decoder.decode(JSONValue.self, from: encoder.encode(EncodedError(error: error))), expected)
    }

    @Test func encodesAutomationErrorsApplicationsFailuresAndSearchErrorsToProtocolContract() throws {
        let encoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes])
        let decoder = JSONDecoder()
        let searchMissing = SearchError(subject: "window", reason: .missing, query: "Prefs", candidates: ["Document", "Inspector"])
        let searchAmbiguous = SearchError(subject: "button", reason: .ambiguous, query: "Save", candidates: ["Save", "Save As"])
        let reasons: [AutomationError.Reason] = buildAutomationReasons(searchMissing: searchMissing)
        try reasons.forEach { reason in
            let fields = try decoder.decode([String: JSONValue].self, from: encoder.encode(EncodedError(error: AutomationError(reason))))
            expectNoDifference(fields["_tag"], .string(reason.is(\.unmatched) ? "SearchError" : "AutomationError"))
        }
        try reasons.forEach { reason in
            let error = AutomationError(reason)
            let fields = try decoder.decode([String: JSONValue].self, from: encoder.encode(EncodedError(error: error, causes: .nest)))
            expectNoDifference(fields["_tag"], .string("AutomationError"))
            switch (reason, fields["cause"]) {
            case (.unmatched, .object(let cause)):
                expectNoDifference(cause["_tag"], .string("SearchError"))
                expectNoDifference(cause["cause"], nil)
            case (.unmatched, _): Issue.record("Expected nested search error")
            default: break
            }
        }
        let actionableSuggestions: [AutomationError.Reason] = [
            .noBackingStore, .noChangeSeen, .outsideWindow, .alreadyRunning, .notOnConsole, .screenLocked, .displayAsleep, .closedToCapture, .spansDisplays, .startsWindowDrag, .hardwareButtonHeld,
            .foregroundRequired
        ]
        #expect(actionableSuggestions.allSatisfy { reason in AutomationError(reason).recoverySuggestion != nil })

        let bareSearch = try decoder.decode(JSONValue.self, from: encoder.encode(searchAmbiguous))
        let expectedSearch = try decoder.decode(JSONValue.self, from: Data(WireFixture.ambiguousSearchJSON.utf8))
        expectNoDifference(bareSearch, expectedSearch)

        let appFailures: [ApplicationError] = [
            ApplicationError(.absent), ApplicationError(.alreadyRunning), ApplicationError(.notRunning), ApplicationError(.outsideScope), ApplicationError(.refused),
            ApplicationError(.unmatched(searchMissing)), ApplicationError(.system(.noSuchFileOrDirectory)), ApplicationError(.foundation(NSError(domain: NSCocoaErrorDomain, code: 1)))
        ]
        try appFailures.forEach { failure in
            let fields = try decoder.decode([String: JSONValue].self, from: encoder.encode(EncodedError(error: failure, causes: .nest)))
            expectNoDifference(fields["_tag"], .string("ApplicationError"))
        }
    }

    @Test func encodesOrderedAutomationFailuresAndProtocolScalars() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let refused = AutomationError(.refused)
        let absent = AutomationError(.absent)
        let expectedRefused: JSONValue = .object(["_tag": .string("AutomationError"), "reason": .string("refused"), "message": .string("refused"), "values": .array([])])
        let expectedAbsent: JSONValue = .object(["_tag": .string("AutomationError"), "reason": .string("absent"), "message": .string("absent"), "values": .array([])])

        let multiple = MultiCauseError(causes: [refused, absent])
        let fields = try decoder.decode([String: JSONValue].self, from: encoder.encode(EncodedError(error: multiple)))
        expectNoDifference(fields["cause"], expectedRefused)

        let aggregate = AggregateError(first: JSONRPC.Reason.fail(error: EncodedError(error: refused)), remaining: [JSONRPC.Reason.die(defect: EncodedError(error: absent))])
        let causeFields = try decoder.decode([String: JSONValue].self, from: encoder.encode(Cause(error: aggregate)))
        expectNoDifference(causeFields["_tag"], .string("Cause"))
        expectNoDifference(causeFields["message"], .string("refused"))
        expectNoDifference(causeFields["data"], .array([.object(["_tag": .string("Fail"), "error": expectedRefused]), .object(["_tag": .string("Die"), "defect": expectedAbsent])]))

        let resultOk = try decoder.decode(JSONValue.self, from: encoder.encode(EncodedResult(Result<Int, AutomationError>.success(7))))
        expectNoDifference(resultOk, .integer(7))
        let errBox = try decoder.decode(JSONValue.self, from: encoder.encode(EncodedResult(Result<Int, AutomationError>.failure(absent))))
        expectNoDifference(errBox, .object(["$error": expectedAbsent]))

        let parsedDate = try Date(WireFixture.appleEventDate, strategy: .iso8601)
        let encodedAE = try decoder.decode(JSONValue.self, from: encoder.encode(AppleEventValue.date(parsedDate)))
        let expectedAE: JSONValue = .object(["_tag": .string("date"), "date": .string(WireFixture.appleEventDate)])
        expectNoDifference(encodedAE, expectedAE)

        let logLine = LogLine(file: URL(string: WireFixture.logLineFile) ?? URL(filePath: "/tmp/app.log"), bytes: Data(WireFixture.logLineText.utf8))
        expectNoDifference(logLine.timestamp, parsedDate)

        let nonFinite = NonFiniteSample(nanDouble: .nan, posInf: .infinity, negInf: -.infinity, nanFloat: .nan, zero: 0.0)
        let sanitized = try decoder.decode(JSONValue.self, from: encoder.encode(FiniteFloatEncoder(nonFinite)))
        let expectedSanitized: JSONValue = .object(["nanDouble": .integer(0), "nanFloat": .integer(0), "negInf": .integer(0), "posInf": .integer(0), "zero": .integer(0)])
        expectNoDifference(sanitized, expectedSanitized)
    }
}
