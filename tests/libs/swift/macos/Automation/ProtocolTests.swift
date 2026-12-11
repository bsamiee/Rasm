internal import AppKit
internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Encoding
internal import Errors
internal import Foundation
internal import Host
internal import Processes
internal import System
internal import TestSupport
internal import Testing
internal import UniformTypeIdentifiers
internal import WindowServer

@testable internal import AppleEvents
@testable internal import Applications
@testable internal import Automation
@testable internal import Diagnostics
@testable internal import RPC

// --- [MODELS] --------------------------------------------------------------------------

private struct ChainedFailure: CustomNSError, LocalizedError {
    static let errorDomain = "ProtocolTests.Chained"
    let label: String
    let underlying: (any Error)?

    var errorCode: Int { 1 }
    var errorDescription: String? { label }
    var errorUserInfo: [String: Any] { underlying.map { cause in [NSUnderlyingErrorKey: cause] } ?? [:] }
}

private struct MultipleUnderlyingFailure: CustomNSError {
    static let errorDomain = "ProtocolTests.MultipleUnderlying"
    let errorCode = 1
    let errors: [any Error]

    var errorUserInfo: [String: Any] { [NSMultipleUnderlyingErrorsKey: errors] }
}

private struct NonFiniteSample: Encodable {
    let nanDouble: Double
    let posInf: Double
    let negInf: Double
    let nanFloat: Float
    let zero: Double
}

private enum WireFixture {
    static let requests: [String] = [
        #"{"jsonrpc":"2.0","id":"req-01","method":"subscribe"}"#,
        #"{"jsonrpc":"2.0","id":"req-02","method":"subscribe","params":null}"#,
        #"{"jsonrpc":"2.0","id":"req-03","method":"installations","params":{"name":"Finder"}}"#,
        #"{"jsonrpc":"2.0","id":"req-04","method":"installation","params":{"url":"file:///System/Applications/TextEdit.app"}}"#,
        #"{"jsonrpc":"2.0","id":"req-05","method":"pasteboard","params":{"content":true}}"#,
        #"{"jsonrpc":"2.0","id":"req-06","method":"watch","params":{"instance":"42@1700000000","mode":"active"}}"#,
        #"{"jsonrpc":"2.0","id":"req-07","method":"release","params":{"instance":"42@1700000000"}}"#,
        #"{"jsonrpc":"2.0","id":"req-08","method":"interface","params":{"instance":"42@1700000000","scope":{"_tag":"rows","ref":3,"from":0,"count":25},"known":{"build":"2026.1","containers":["win:0/toolbar:0"],"labels":["Save"]}}}"#,
        #"{"jsonrpc":"2.0","id":"req-09","method":"intern","params":{"instance":"42@1700000000","locators":["[{\"key\":{\"identifier\":{\"value\":\"toolbar\"}},\"role\":\"AXWindow\"}]","[{\"key\":{\"label\":{\"value\":\"saveas\"}},\"role\":\"AXMenuItem\"}]"]}}"#,
        #"{"jsonrpc":"2.0","id":"req-10","method":"installationsOpening","params":{"document":"file:///tmp/notes.txt"}}"#,
        #"{"jsonrpc":"2.0","id":"req-11","method":"launch","params":{"url":"file:///System/Applications/TextEdit.app","documents":["file:///tmp/notes.txt"],"arguments":["--clean"],"environment":{"LANG":"en_US.UTF-8"},"new":true,"opening":{"mode":"readOnly"}}}"#,
        #"{"jsonrpc":"2.0","id":"req-12","method":"act","params":{"instance":"42@1700000000","steps":[{"_tag":"key","key":"k","modifiers":["command"],"hold":120,"count":1,"from":"accessibility"},{"_tag":"pointer","pointer":[12.5,48.0,0.75,0.1,-0.2],"path":[[20.0,50.0,0.5,0.0,0.0]],"button":"left","modifiers":[],"windows":[101],"from":"window"},{"_tag":"press","at":7,"action":"AXPress","to":"Updated","range":{"location":0,"length":4},"from":"accessibility"},{"_tag":"hold","modifiers":["shift"],"hold":250}],"record":{"source":{"_tag":"windows","numbers":[101]},"longestSide":1280,"keyFrameLimit":4}}}"#,
        #"{"jsonrpc":"2.0","id":"req-13","method":"activate","params":{"instance":"42@1700000000"}}"#,
        #"{"jsonrpc":"2.0","id":"req-14","method":"quit","params":{"instance":"42@1700000000","mode":"discarding"}}"#,
        #"{"jsonrpc":"2.0","id":"req-15","method":"dictionary","params":{"url":"file:///System/Applications/Finder.app"}}"#,
        #"{"jsonrpc":"2.0","id":"req-16","method":"execute","params":{"instance":"42@1700000000","arguments":{"direct":{"_tag":"date","date":"2026-04-01T12:34:56.789Z"},"flag":true,"target":{"_tag":"file","url":"file:///tmp/notes.txt"}}}}"#,
        #"{"jsonrpc":"2.0","id":"req-17","method":"capture","params":{"instance":"42@1700000000","source":{"_tag":"region","frame":[[0,0],[1920,1080]]},"longestSide":1440,"mode":{"_tag":"still","annotations":[{"frame":[[10,20],[100,40]],"label":"Submit"}],"text":true}}}"#,
        #"{"jsonrpc":"2.0","id":"req-18","method":"capture","params":{"instance":"42@1700000000","source":{"_tag":"element","ref":9},"mode":{"_tag":"recording","keyFrameLimit":6,"duration":1500,"movie":"file:///tmp/capture.mov"}}}"#,
        #"{"jsonrpc":"2.0","id":"req-19","method":"screen","params":{"longestSide":1024}}"#,
        #"{"jsonrpc":"2.0","id":"req-20","method":"scale","params":{"image":"AQIDBA==","longestSide":512}}"#,
        #"{"jsonrpc":"2.0","id":"req-21","method":"diagnostics","params":{"application":{"url":"file:///System/Applications/TextEdit.app","instance":"42@1700000000"},"folders":[{"url":"file:///var/log/app","glob":"*.log"}],"since":5000,"limit":25,"find":"timeout"}}"#,
    ]

    static let ambiguousSearchJSON =
        #"{"_tag":"SearchError","reason":{"_tag":"Ambiguous"},"subject":"button","query":"Save","#
        + #""candidates":["Save","Save As"],"message":"Multiple button matching Save, nearest: Save and Save As"}"#
    static let appleEventDate = "2026-04-01T12:34:56.789Z"
    static let logLineFile = "file:///tmp/app.log"
    static let logLineText = #"{"timestamp":"2026-04-01T12:34:56.789Z","msg":"ok"}"#
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func written(_ value: some Encodable) throws -> String? {
    let encoder = JSONLines.encoder(sortedKeys: true)
    return String(data: try encoder.encode(value), encoding: .utf8)
}

private func read<Value: Decodable>(_: Value.Type, _ text: String) throws -> Value {
    try JSONDecoder().decode(Value.self, from: Data(text.utf8))
}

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
        case ("act", .act(_, steps: let steps, record: .some)): expectNoDifference(steps.count, 4)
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
        case ("diagnostics", .diagnostics(application: .some, folders: let folders, since: .some, limit: 25, find: "timeout")):
            expectNoDifference(folders.count, 1)
        default: Issue.record("Unexpected decoded request \(method) -> \(request)")
    }
}

private func buildInstanceChanges(sampleURL: URL, window: InstanceState.Window, report: CrashReport, termination: InstanceState.Termination) -> [InstanceEvent.Change] {
    let lifecycle: [InstanceEvent.Change] = [
        .started(identifier: "com.apple.TextEdit", name: "TextEdit", url: sampleURL),
        .opened(container: 1, kind: .dialog, title: "Save", text: ["Save?"], buttons: [.init(ref: 2, label: "Save")]),
        .closed(container: 1, kind: .dialog, title: "Save", front: "win:0"),
        .prompting(
            container: 1,
            kind: .prompt,
            title: "Unlock",
            text: ["Password"],
            answers: [.init(ref: 2, label: "OK")],
            default: 2,
            cancel: 3,
            close: 4,
            secure: .init(ref: 5, label: "Password"),
            activation: .foreground,
        ),
        .consenting(granted: true),
    ]
    let controls: [InstanceEvent.Change] = [
        .focused(control: 2, kind: .text),
        .value(control: 2, kind: .text, value: .text(value: "hello")),
        .selection(control: 3, kind: .choice, evidence: .marked),
        .title(control: 4),
        .expanded(control: 5),
        .moved(container: 1, kind: .window, frame: CGRect(x: 0, y: 0, width: 200, height: 100)),
        .window(change: .moved, window: window),
        .frontmost(active: true),
        .hidden(hidden: true),
        .status(status: .responding),
    ]
    let feedback: [InstanceEvent.Change] = [
        .announced(text: "Saved", priority: .low),
        .announced(text: "Saved", priority: .medium),
        .announced(text: "Saved", priority: .high),
        .reported(report: report),
        .sampled(report: sampleURL),
        .exited(termination: termination),
    ]
    return lifecycle + controls + feedback
}

private func buildAutomationReasons(searchMissing: SearchError) -> [AutomationReason] {
    let core: [AutomationReason] = [
        .alreadyRunning, .outsideClaim, .unanswered, .unansweredMayHaveRun,
        .notOpen(nearest: ["Notes"]), .disabled, .secureField, .readBack(.text("actual")),
        .noChangeSeen, .refused, .undelivered(routes: [.system: .refused]), .systemShortcut,
    ]
    let interaction: [AutomationReason] = [
        .frontElsewhere("Finder"), .keyFocusElsewhere("Finder"), .covered(by: "Modal"),
        .closedToCapture, .invalidValue(.text("bad")), .pastReplyDeadline(.seconds(5)),
        .frontListHeld(entries: 3), .outsideWindow, .absent, .noBackingStore,
    ]
    let display: [AutomationReason] = [
        .spansDisplays, .outsideDisplays, .noEncoder(extensions: ["mov"]), .notOnConsole,
        .screenLocked, .displayAsleep, .accessibility(AccessibilityStatus(.failure)),
        .windowServer(GraphicsStatus(CGError(rawValue: 1000) ?? .failure)),
    ]
    let nested: [AutomationReason] = [
        .event(DomainError<AppleEventReason>(subject: "ae", reason: .undeclared)),
        .process(DomainError<ProcessReason>(subject: "proc", reason: .cancelled)),
        .attempts([DomainError<AutomationReason>(subject: "first", reason: .absent)]),
        .system(.permissionDenied),
        .foundation(NSError(domain: NSCocoaErrorDomain, code: 1)),
        .cancelled, .unmatched(searchMissing),
    ]
    return core + interaction + display + nested
}

// --- [COMPOSITION] ---------------------------------------------------------------------

@Suite
struct ProtocolTests {
    // --- [WIRE]

    @Test
    func writesEachAccessibilityValueWithItsTypeAsTag() throws {
        let values: [AttributeValue] = [.bool(value: false), .range(location: 2, length: 5), .list(values: [.element(id: 9), .text(value: "Untitled")]), .refused(error: Lenient(rawValue: -25_204))]
        expectNoDifference(
            try written(values),
            #"[{"_tag":"bool","value":false},{"_tag":"range","length":5,"location":2},{"_tag":"list","values":[{"_tag":"element","id":9},{"_tag":"text","value":"Untitled"}]},{"_tag":"refused","error":-25204}]"#,
        )
    }

    @Test
    func readsEachValueTypeScriptWritesAsJSONType() throws {
        expectNoDifference(try read([AttributeValue.Scalar].self, #"[true,1,1.5,"1.5"]"#), [.bool(true), .number(1), .number(1.5), .text("1.5")])
    }

    @Test(arguments: ["null", "[true]", #"{"value":true}"#])
    func refusesValueThatIsNotBooleanNumberOrString(text: String) {
        #expect(throws: DecodingError.self) { try read(AttributeValue.Scalar.self, text) }
    }

    @Test
    func writesRoutesActivationsAndPasteboardContentWithCaseAsTag() throws {
        expectNoDifference(try written([InputRoute.window(number: 41), .system]), #"[{"_tag":"window","number":41},{"_tag":"system"}]"#)
        expectNoDifference(try written([ApplicationSession.ActivationState.foreground, .background]), #"[{"_tag":"foreground"},{"_tag":"background"}]"#)
        expectNoDifference(try written([Pasteboard.Content.text(value: "copied"), .withheld]), #"[{"_tag":"text","value":"copied"},{"_tag":"withheld"}]"#)
    }

    @Test
    func writesEachInstanceChangeWithLabelsBesideTag() throws {
        let changes: [InstanceEvent.Change] = [
            .frontmost(active: false), .hidden(hidden: true), .started(identifier: nil, name: "Finder", url: nil), .status(status: .unresponsive(thread: .sleeping)), .status(status: .launching),
            .prompting(container: 4, kind: .dialog, title: "Save", text: ["Save changes?"], answers: [], default: 7, cancel: 8, close: nil, secure: nil, activation: nil),
            .announced(text: "Exported", priority: .high),
        ]
        expectNoDifference(
            try written(changes),
            #"[{"_tag":"frontmost","active":false},{"_tag":"hidden","hidden":true},{"_tag":"started","name":"Finder"},{"_tag":"status","status":{"_tag":"unresponsive","thread":"sleeping"}},{"_tag":"status","status":{"_tag":"launching"}},{"_tag":"prompting","answers":[],"cancel":8,"container":4,"default":7,"kind":"dialog","text":["Save changes?"],"title":"Save"},{"_tag":"announced","priority":"high","text":"Exported"}]"#,
        )
    }

    @Test
    func writesWindowChangeByCaseName() throws {
        let row = InstanceState.Window(
            owner: 501,
            number: 43,
            frame: CGRect(x: 10, y: 30, width: 800, height: 600),
            layer: 0,
            onScreen: true,
        )
        let data = try JSONEncoder().encode(InstanceEvent.Change.window(change: .moved, window: row))
        guard case .object(let fields) = try JSONDecoder().decode(JSONValue.self, from: data) else {
            Issue.record("Expected JSON object for window change")
            return
        }
        expectNoDifference(fields["change"], .string("moved"))
    }

    @Test
    func readsEachScopeTypeScriptWritesByTag() throws {
        let scopes: [InterfaceTree.ReadScope] = try read(
            [InterfaceTree.ReadScope].self,
            #"[{"_tag":"application"},{"_tag":"container","ref":4},{"_tag":"menu","ref":6},{"_tag":"rows","ref":8,"from":20,"count":10},{"_tag":"text","ref":5},{"_tag":"menus"}]"#,
        )
        expectNoDifference(
            scopes.map(String.init(describing:)),
            ["application", "container(ref: 4)", "menu(ref: 6)", "rows(ref: 8, from: 20, count: 10)", "text(ref: 5)", "menus"],
        )
    }

    @Test
    func readsEachCaptureSourceTypeScriptWritesByTag() throws {
        expectNoDifference(
            try read([Capture.Source].self, #"[{"_tag":"windows","numbers":[12,13]},{"_tag":"element","ref":5},{"_tag":"region","frame":[[10,20],[300,200]]}]"#),
            [.windows(numbers: [12, 13]), .element(ref: 5), .region(frame: CGRect(x: 10, y: 20, width: 300, height: 200))],
        )
    }

    @Test
    func writesEachStoredLocatorBackAsInterfaceMapText() throws {
        let stored: [String] = [
            #"[{"key":{"identifier":{"value":"toolbar"}},"role":"AXWindow"},{"key":{"document":{"type":"public.plain-text"}},"role":"AXTextArea"}]"#,
            #"[{"key":{"label":{"value":"saveas"}},"role":"AXMenuItem"},{"key":{"sole":{}},"role":"AXMenu"},{"key":{"members":{}},"role":"AXRadioButton"}]"#,
            #"[{"key":{"offset":{"by":2}},"role":"AXButton"},{"key":{"offset":{"by":1,"from":{"key":{"sole":{}},"role":"AXGroup"}}},"role":"AXRow"}]"#,
        ]
        let locators: [Locator] = try read([Locator].self, String(decoding: try JSONEncoder().encode(stored), as: UTF8.self))
        expectNoDifference(try read([String].self, written(locators) ?? ""), stored)
    }

    @Test
    func keysEachSiblingByFirstUniqueKey() {
        let steps: [Locator.Step] = Locator.Step.distinguish([
            (role: .button, keys: [.identifier(value: "save"), .label(value: "save"), .sole]), (role: .button, keys: [.label(value: "save"), .sole]), (role: .button, keys: [.sole]),
        ])
        expectNoDifference(steps.map(\.key), [.identifier(value: "save"), .label(value: "save"), .sole])
    }

    @Test
    func printsTwoDocumentsOfOneTypeWhileTheirStepsStayApart() throws {
        let urls: [URL] = ["A", "B"].map { name in URL(filePath: "/Users/Shared").appending(component: name).appendingPathExtension(for: .plainText) }
        let locators: [Locator] = Locator.Step.distinguish(urls.map { url in (role: NSAccessibility.Role.window, keys: [.document(at: url), .sole]) }).map { step in Locator(steps: [step]) }
        #expect(locators[0] != locators[1])
        expectNoDifference(try locators.map { locator in try locator.text() }, Array(repeating: #"[{"key":{"document":{"type":"public.plain-text"}},"role":"AXWindow"}]"#, count: 2))
    }

    @Test(arguments: [#"{"_tag":"window","ref":4}"#, #"{"container":{"ref":4}}"#])
    func refusesScopeWithNoTagNamingCase(text: String) {
        #expect(throws: DecodingError.self) { try read(InterfaceTree.ReadScope.self, text) }
    }

    @Test
    func decodesActionStepPressWithObjectTextRangeAndCaptureModeDefaults() throws {
        let step = try read(ActionStep.self, #"{"_tag":"press","at":4,"range":{"location":2,"length":5},"to":"hi"}"#)
        guard case .replace(ref: 4, range: .characters(2..<7), text: "hi") = step.action else {
            Issue.record("Unexpected action \(step.action)")
            return
        }
        let still = try read(Capture.Mode.self, #"{"_tag":"still","annotations":[]}"#)
        guard case .still(let annotations, text: false) = still else {
            Issue.record("Unexpected capture mode \(still)")
            return
        }
        #expect(annotations.isEmpty)
        let recording = try read(Capture.Mode.self, #"{"_tag":"recording","keyFrameLimit":4,"duration":1500}"#)
        guard case .recording(let limit, let duration, nil) = recording else {
            Issue.record("Unexpected capture mode \(recording)")
            return
        }
        expectNoDifference(limit.rawValue, 4)
        expectNoDifference(duration, .milliseconds(1500))
        #expect(throws: DecodingError.self) {
            try read(ActionStep.self, #"{"_tag":"press","at":4,"action":"AXRaise"}"#)
        }
        #expect(throws: DecodingError.self) {
            try read(ActionStep.self, #"{"_tag":"hold","modifiers":[],"hold":100}"#)
        }
    }

    @Test
    func formatsUndeliveredRouteFailuresWithoutInvalidUnderlyingErrors() throws {
        let error = DomainError<AutomationReason>(subject: "click", reason: .undelivered(routes: [.window: .covered(by: "Dock"), .system: .frontElsewhere("Finder")]))
        expectNoDifference((error as NSError).userInfo[NSMultipleUnderlyingErrorsKey] as? [AnyHashable], nil)
        let encoded = try JSONDecoder().decode(JSONValue.self, from: JSONLines.encoder(sortedKeys: true).encode(EncodedError(error: error)))
        expectNoDifference(
            encoded,
            .object([
                "_tag": .string("AutomationError"),
                "subject": .string("click"),
                "reason": .string("undelivered"),
                "values": .array([.string("system front elsewhere Finder, window covered Dock")]),
                "message": .string("click undelivered system front elsewhere Finder, window covered Dock"),
            ]),
        )
    }

    // --- [PROTOCOL]

    @Test
    func decodesAllNineteenRpcRequestsIncludingSubscribeOmittedAndNullParams() throws {
        let decoder = JSONDecoder()
        let decodedMethods: [String] = try WireFixture.requests.compactMap { raw in
            let incoming = try JSONLines.decode(Incoming<AutomationRequest>.self, from: Data((raw + "\n").utf8), using: decoder)
            guard case .call(_, let method, _, .success(let request)) = incoming else {
                Issue.record("Expected valid Incoming.call for \(raw)")
                return nil
            }
            assertDecodedRequest(method, request)
            return method
        }
        let uniqueMethodCount: Int = Set(decodedMethods).count
        let subscribeCount: Int = decodedMethods.count(where: { method in method == "subscribe" })
        expectNoDifference(uniqueMethodCount, 19)
        expectNoDifference(subscribeCount, 2)
    }

    @Test
    func emitsMultiElementChunkArrayThroughRPCServer() async throws {
        let (lines, input) = AsyncThrowingStream<Data, any Error>.makeStream()
        let (written, writer) = AsyncStream<JSONValue>.makeStream()
        let serving: Task<Void, any Error> = Task {
            defer { writer.finish() }
            try await RPCServer.serve(
                reading: lines,
                writing: { line in writer.yield(try JSONDecoder().decode(JSONValue.self, from: line)) },
                onDrop: { failure in Issue.record(failure) },
                { (_: AutomationRequest) async throws -> RPCServer.Response in
                    let synthetic = LoginSession(onConsole: true, locked: false, asleep: false, secureInput: false)
                    let chunkItems: [any Encodable & Sendable] = [synthetic, synthetic]
                    return .chunks([chunkItems].async)
                },
            )
        }
        let call = JSONValue.object(["jsonrpc": .string("2.0"), "id": .string("sub-1"), "method": .string("subscribe")])
        input.yield(try JSONLines.encode(call, using: JSONEncoder()))
        var output = written.makeAsyncIterator()
        let chunkFrame = try #require(await output.next(isolation: nil))
        input.finish()
        guard case .object(let fields) = chunkFrame else {
            Issue.record("Expected JSON object frame")
            return
        }
        expectNoDifference(fields["chunk"], .bool(true))
        expectNoDifference(fields["id"], .string("sub-1"))
        guard case .array(let elements)? = fields["result"] else {
            Issue.record("Expected array result on chunk frame")
            return
        }
        let elementCount: Int = elements.count
        expectNoDifference(elementCount, 2)
        try await serving.value
    }

    @Test
    func encodesAllInstanceEventChangesIncludingPriorities() async throws {
        let process = try #require(ProcessInstance(rawValue: "42@1700000000"))
        let date = Date(timeIntervalSince1970: 1_775_046_896.789)
        let sampleURL = URL(filePath: "/tmp/sample.txt")
        let window = InstanceState.Window(
            owner: 501,
            number: 43,
            frame: CGRect(x: 0, y: 0, width: 100, height: 100),
            layer: 0,
            onScreen: true,
        )
        try await withTemporaryDirectory { directory in
            let reportURL = directory.appending(component: "protocol.ips")
            let body = #"{"pid":\#(process.pid),"captureTime":"2026-11-30 16:55:31.5000 -0600","procPath":"/Applications/Worker.app/Contents/MacOS/Worker"}"#
            try Data((#"{"bug_type":"309"}"# + "\n" + body).utf8).write(to: reportURL)
            let report = try #require(try CrashReport(reportURL))
            let termination = InstanceState.Termination(exit: .statusWithheld(detail: [.memory]), report: nil)
            let changes: [InstanceEvent.Change] = buildInstanceChanges(sampleURL: sampleURL, window: window, report: report, termination: termination)
            let pushedCount: Int = changes.count(where: { change in InstanceEvent(instance: process, sequence: 1, at: date, change: change).isPushed })
            expectNoDifference(pushedCount, 16)
            let encoder = JSONLines.encoder(sortedKeys: true)
            let decoder = JSONDecoder()
            let encoded: [JSONValue] = try changes.map { change in
                try decoder.decode(JSONValue.self, from: encoder.encode(InstanceEvent(instance: process, sequence: 1, at: date, change: change)))
            }
            let encodedCount: Int = encoded.count
            expectNoDifference(encodedCount, 21)
            let announcedPriorities: [JSONValue] = encoded.compactMap { entry in
                guard case .object(let fields) = entry, case .object(let change)? = fields["change"], case .string("announced")? = change["_tag"] else { return nil }
                return change["priority"]
            }
            expectNoDifference(announcedPriorities, [.string("low"), .string("medium"), .string("high")])
        }
    }

    @Test
    func encodesAutomationErrorsApplicationsFailuresAndSearchErrorsToProtocolContract() throws {
        let encoder = JSONLines.encoder(sortedKeys: true)
        let decoder = JSONDecoder()
        let searchMissing = SearchError(subject: "window", reason: .missing, query: "Prefs", candidates: ["Document", "Inspector"])
        let searchAmbiguous = SearchError(subject: "button", reason: .ambiguous, query: "Save", candidates: ["Save", "Save As"])
        let reasons: [AutomationReason] = buildAutomationReasons(searchMissing: searchMissing)
        let reasonCount: Int = reasons.count
        expectNoDifference(reasonCount, 37)

        let encodedErrors: [JSONValue] = try reasons.map { reason in
            try decoder.decode(JSONValue.self, from: encoder.encode(EncodedError(error: DomainError<AutomationReason>(subject: "s", reason: reason))))
        }
        for (reason, encoded) in zip(reasons, encodedErrors) {
            guard case .object(let fields) = encoded else {
                Issue.record("Expected encoded object")
                return
            }
            if case .unmatched = reason {
                expectNoDifference(fields["_tag"], .string("SearchError"))
            } else {
                expectNoDifference(fields["_tag"], .string("AutomationError"))
            }
        }
        for reason in reasons {
            let error = DomainError<AutomationReason>(subject: "s", reason: reason)
            let nested = try decoder.decode(JSONValue.self, from: encoder.encode(EncodedError(error: error, search: .nest)))
            guard case .object(let fields) = nested else {
                Issue.record("Expected stated error object")
                return
            }
            expectNoDifference(fields["_tag"], .string("AutomationError"))
            if case .unmatched = reason {
                guard case .object(let cause)? = fields["cause"] else {
                    Issue.record("Expected nested search error")
                    return
                }
                expectNoDifference(cause["_tag"], .string("SearchError"))
                expectNoDifference(cause["cause"], nil)
            }
        }
        let actionableSuggestions: [AutomationReason] = [
            .noBackingStore, .frontElsewhere("Finder"), .alreadyRunning, .notOnConsole, .screenLocked, .displayAsleep, .closedToCapture, .spansDisplays,
        ]
        #expect(actionableSuggestions.allSatisfy { reason in DomainError<AutomationReason>(subject: "s", reason: reason).recoverySuggestion != nil })

        let bareSearch = try decoder.decode(JSONValue.self, from: encoder.encode(searchAmbiguous))
        let expectedSearch = try decoder.decode(JSONValue.self, from: Data(WireFixture.ambiguousSearchJSON.utf8))
        expectNoDifference(bareSearch, expectedSearch)

        let appFailures: [DomainError<ApplicationReason>] = [
            DomainError<ApplicationReason>(subject: "a", reason: .absent),
            DomainError<ApplicationReason>(subject: "b", reason: .alreadyRunning),
            DomainError<ApplicationReason>(subject: "c", reason: .notRunning),
            DomainError<ApplicationReason>(subject: "d", reason: .outsideScope),
            DomainError<ApplicationReason>(subject: "e", reason: .refused),
            DomainError<ApplicationReason>(subject: "f", reason: .unmatched(searchMissing)),
            DomainError<ApplicationReason>(subject: "g", reason: .system(.noSuchFileOrDirectory)),
            DomainError<ApplicationReason>(subject: "h", reason: .foundation(NSError(domain: NSCocoaErrorDomain, code: 1))),
        ]
        for failure in appFailures {
            let encoded = try decoder.decode(JSONValue.self, from: encoder.encode(EncodedError(error: failure, search: .nest)))
            guard case .object(let fields) = encoded else {
                Issue.record("Expected object for ApplicationError")
                return
            }
            expectNoDifference(fields["_tag"], .string("ApplicationError"))
        }
    }

    @Test
    func capsCauseChainAtDepthTwoTruncatesAtSixtyFourAndPreservesScalars() throws {
        let encoder = JSONLines.encoder(sortedKeys: true)
        let decoder = JSONDecoder()

        let deep = ChainedFailure(label: "d0", underlying: ChainedFailure(label: "d1", underlying: ChainedFailure(label: "d2", underlying: ChainedFailure(label: "d3", underlying: nil))))
        let decodedChain = try decoder.decode(JSONValue.self, from: encoder.encode(EncodedError(error: deep)))
        guard case .object(let d0) = decodedChain, case .object(let d1)? = d0["cause"], case .object(let d2)? = d1["cause"] else {
            Issue.record("Expected depth-2 cause chain")
            return
        }
        let hasDepthThreeCause: Bool = d2["cause"] != nil
        expectNoDifference(hasDepthThreeCause, false)

        let multiple = MultipleUnderlyingFailure(errors: [
            DomainError<AutomationReason>(subject: "first", reason: .absent),
            DomainError<AutomationReason>(subject: "second", reason: .refused),
        ])
        let encodedMultiple = try decoder.decode(JSONValue.self, from: encoder.encode(EncodedError(error: multiple)))
        guard case .object(let multFields) = encodedMultiple, case .object(let firstChild)? = multFields["cause"] else {
            Issue.record("Expected first underlying child")
            return
        }
        expectNoDifference(firstChild["subject"], .string("first"))

        let aggregate = AggregateError(
            first: RPC.Reason.fail(DomainError<AutomationReason>(subject: "first", reason: .absent)),
            remaining: [RPC.Reason.fail(DomainError<AutomationReason>(subject: "second", reason: .refused))],
        )
        let causeJSON = try decoder.decode(JSONValue.self, from: encoder.encode(Cause(error: aggregate)))
        guard case .object(let causeFields) = causeJSON, case .array(let reasons)? = causeFields["data"] else {
            Issue.record("Expected Cause envelope")
            return
        }
        expectNoDifference(causeFields["_tag"], .string("Cause"))
        expectNoDifference(reasons.count, 2)

        let resultOk = try decoder.decode(JSONValue.self, from: encoder.encode(EncodedResult(Result<Int, DomainError<AutomationReason>>.success(7))))
        expectNoDifference(resultOk, .integer(7))
        let resultErr = try decoder.decode(
            JSONValue.self,
            from: encoder.encode(EncodedResult(Result<Int, DomainError<AutomationReason>>.failure(DomainError<AutomationReason>(subject: "s", reason: .absent)))),
        )
        guard case .object(let errBox) = resultErr else {
            Issue.record("Expected $error envelope")
            return
        }
        let isSingleErrorBox: Bool = errBox.keys.count == 1 && errBox["$error"] != nil
        expectNoDifference(isSingleErrorBox, true)

        let parsedDate = try Date(iso8601: WireFixture.appleEventDate)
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
