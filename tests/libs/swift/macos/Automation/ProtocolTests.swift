internal import AccessibilityControl
internal import AppKit
internal import AsyncAlgorithms
internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Encoding
internal import Foundation
internal import JSONRPC
internal import Keyboard
internal import OrderedCollections
internal import Search
internal import TestSupport
internal import Testing

@testable internal import Applications
@testable internal import Automation
@testable internal import Processes

// --- [OPERATIONS] ----------------------------------------------------------------------

private func written(_ value: some Encodable) throws -> String {
    let encoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes])
    return String(decoding: try encoder.encode(value), as: UTF8.self)
}

private func read<Value: Decodable>(_: Value.Type, _ text: String) throws -> Value { try JSONDecoder().decode(Value.self, from: Data(text.utf8)) }

private func replyToDecodedRequest(_ method: String, _ request: AutomationRequest) throws -> Server.Response {
    switch (method, request) {
    case ("subscribe", .subscribe), ("installations", .installations(name: "Finder")), ("pasteboard", .pasteboard(content: true)), ("release", .release),
        ("interface", .interface(_, scope: .rows(ref: 3, from: 0, count: 25), known: .some)), ("activate", .activate), ("screen", .screen(longestSide: .some)),
        ("capture", .capture(_, .region, longestSide: .some, mode: .still)), ("capture", .capture(_, .element(ref: .control(9)), longestSide: nil, mode: .recording)):
        break
    case ("watch", .watch(let process, mode: .active)): expectNoDifference(process.rawValue, "42@1700000000")
    case ("installation", .installation(let url)): expectNoDifference(url.absoluteString, "file:///System/Applications/TextEdit.app")
    case ("installationsOpening", .installationsOpening(let document)): expectNoDifference(document.absoluteString, "file:///tmp/notes.txt")
    case ("intern", .intern(_, locators: let locators)): expectNoDifference(locators.count, 2)
    case ("query", .query(let process, .select(let selection))):
        expectNoDifference(process.rawValue, "42@1700000000")
        switch (selection.root, selection.candidates) {
        case (.window(id: 317), .root): break
        default: Issue.record("Expected the named window alone")
        }
        expectNoDifference(selection.attributes, [.children])
        expectNoDifference(selection.details, [.actions])
        expectNoDifference(selection.checkingSettable, [.value])
        expectNoDifference(selection.offset, 4)
        expectNoDifference(selection.limit, 6)
        expectNoDifference(selection.maxArrayCount, 2)
        expectNoDifference(selection.arrayOffsets, [.children: 8])
    case ("query", .query(let process, .inspect(root: .point(let at, window: 101), inspection: let inspection))):
        expectNoDifference(process.rawValue, "42@1700000001")
        expectNoDifference(at, CGPoint(x: 18, y: 42))
        expectNoDifference(inspection.attributes, ["AXParent", "AXIndex", "AXValue"])
        expectNoDifference(inspection.relationships, ["AXChildren"])
        expectNoDifference(inspection.maxArrayCount, 3)
        expectNoDifference(inspection.arrayOffsets, ["AXChildren": 2])
        expectNoDifference(inspection.details, [.attributeNames, .actionDescriptions, .parameterizedAttributes])
        expectNoDifference(inspection.checkingSettable, ["AXValue"])
        expectNoDifference(inspection.xml, .unprotected)
        return try .value(pagedInspection())
    case ("launch", .launch(let url, let documents, let arguments, let environment, new: true, let parameters, instance: nil, activate: false?, within: let within?)):
        expectNoDifference(url.absoluteString, "file:///System/Applications/TextEdit.app")
        expectNoDifference(documents.map(\.absoluteString), ["file:///tmp/notes.txt"])
        expectNoDifference(arguments, ["--clean"])
        expectNoDifference(environment, ["LANG": "en_US.UTF-8"])
        expectNoDifference(parameters["mode"]?.text, "readOnly")
        expectNoDifference(within.duration, .milliseconds(2450))
    case ("launch", .launch(let url, let documents, let arguments, let environment, new: false, let parameters, instance: let process?, activate: true?, within: let within?)):
        expectNoDifference(url.absoluteString, "file:///System/Applications/TextEdit.app")
        expectNoDifference(process.rawValue, "42@1700000001")
        expectNoDifference(arguments, [])
        expectNoDifference(environment, [:])
        expectNoDifference(documents.map(\.absoluteString), ["file:///tmp/outline.rtf"])
        expectNoDifference(parameters["mode"]?.text, "editing")
        expectNoDifference(within.duration, .milliseconds(3650))
    case ("act", .act(let process, steps: let steps, record: let recording?, observe: let observe?, through: .window, batch: .independent)):
        expectNoDifference(process.rawValue, "42@1700000000")
        expectNoDifference(steps.map(\.from), [.accessibility, .window, .accessibility, nil, nil, nil, nil, nil, nil])
        expectNoDifference(recording.source, .windows(numbers: [101]))
        expectNoDifference(observe, [.files, .pixels, .pasteboard])
        return .value(performedAction(for: steps))
    case ("quit", .quit(_, mode: .discarding, within: let limit?)): expectNoDifference(limit.duration, .seconds(5))
    case ("dictionary", .dictionary(let url, instance: let process?, prompting: true?, within: let within?)):
        expectNoDifference(url.absoluteString, "file:///System/Applications/TextEdit.app")
        expectNoDifference(process.rawValue, "42@1700000001")
        expectNoDifference(within.duration, .milliseconds(1250))
    case ("execute", .execute(let process, command: "aevtodoc", arguments: let arguments, within: let within?)):
        expectNoDifference(process.rawValue, "42@1700000001")
        expectNoDifference(arguments["flag"]?.bool, true)
        expectNoDifference(arguments["direct"]?[case: \.date], eventDate)
        expectNoDifference(arguments["target"]?[case: \.file]?.absoluteString, "file:///tmp/notes.txt")
        expectNoDifference(within.duration, .milliseconds(2750))
    case ("scale", .scale(image: let bytes, longestSide: let side)):
        expectNoDifference(bytes, Data([1, 2, 3, 4]))
        expectNoDifference(side.rawValue, 512)
    case ("diagnostics", .diagnostics(application: let application?, folders: let folders, since: let since?, limit: 25, find: "timeout")):
        expectNoDifference(application.url.absoluteString, "file:///System/Applications/TextEdit.app")
        expectNoDifference(application.instance?.rawValue, "42@1700000000")
        expectNoDifference(folders.map(\.url.absoluteString), ["file:///var/log/app"])
        expectNoDifference(folders.map(\.glob), ["*.log"])
        expectNoDifference(since.duration, .seconds(5))
    default: Issue.record("Unexpected decoded request \(method) -> \(request)")
    }
    return .value(nil)
}

// --- [FIXTURES] ------------------------------------------------------------------------

private struct RecordedMessages: Decodable {
    static let recorded = Result { try JSONDecoder().decode(Self.self, from: Data(contentsOf: try #require(Bundle.module.url(forResource: "server-messages", withExtension: "json")))) }

    let requests: [[String: JSONValue]]
    let responses: [[String: JSONValue]]
    let pushes: [[String: JSONValue]]
    let failures: [[String: JSONValue]]
}

private func pagedInspection() throws -> InterfaceQuery.Results {
    let session = try #require(UUID(uuidString: "550e8400-e29b-41d4-a716-446655440000"))
    let root = ElementReference.bound(.init(session: session, slot: 0))
    let child = ElementReference.bound(.init(session: session, slot: 1))
    let bindings = [1: child]
    let children = AttributeValue<Int>.list(values: [.element(id: 1), .element(id: 8), .malformed])
    let page = ElementSnapshot<Int>.Field(name: .children, observation: .value(children), count: 10, offset: 2)
    let fields: [(NSAccessibility.Attribute, AttributeValue<Int>)] = [
        (.parent, .element(id: 7)), (.init(rawValue: "AXIndex"), .integer(value: Int.max)),
        (.value, .attributedText(value: .init("Visit", runs: [.init(range: 0..<5, attributes: ["AXAttachment": .element(id: 8), "AXDetails": .truncated])])))
    ]
    let nodes: [InterfaceQuery.Inspection.Result.Node] = [
        .init(
            reference: root, depth: 0, source: .element, frame: nil,
            attributes: fields.map { name, value in InterfaceQuery.Results.Field<Int>(.init(name: name, observation: .value(value)), limit: 3).bind(bindings) },
            edges: [InterfaceQuery.Results.Field(page, limit: 3).bind(bindings)],
            actions: EncodedResult(
                Result<[InterfaceQuery.Inspection.Result.Node.Action], AutomationError>.success([
                    .init(identifier: "AXPress", description: EncodedResult(Result<String?, Never>.success(nil))),
                    .init(identifier: "AXShowMenu", description: EncodedResult(Result<String?, AutomationError>.failure(.unanswered)))
                ])), parameterizedAttributes: EncodedResult(Result<[String], AutomationError>.failure(.refused)), limits: [.array], error: nil,
            attributeNames: EncodedResult(Result<[String], Never>.success(["AXChildren", "AXValue"])), writability: ["AXValue": EncodedResult(Result<Bool, Never>.success(false))]),
        .init(
            reference: child, depth: 1, source: .recovered, frame: nil, attributes: [.init(name: "AXValue", observation: .read(.malformed))], edges: [], actions: nil, parameterizedAttributes: nil,
            limits: [], error: nil)
    ]
    return .init(matches: [], visited: 2, limits: [.results, .array], inspection: .init(root: root, nodes: nodes, unbound: 2, xml: #"<hierarchy root="0" visited="2"/>"#))
}

private let eventDate = Date(timeIntervalSince1970: 1_775_046_896.789)

private func performedAction(for steps: [ActionStep]) -> ApplicationSession.PerformedAction {
    let performed: [Result<ActionStep.StepOutcome, AutomationError>] = [
        .success(
            .init(
                proof: .change, route: .window(number: 101), inputDelivery: .init(posted: 2, processReceipt: false, receivedEvent: 1, uncertain: true),
                tried: [.init(route: .accessibility, failure: .readBack(nil))], observationFailure: .unansweredMayHaveRun, activation: .restored(back: true),
                popUps: [.init(window: 202, closed: true)], scrolled: .init(horizontal: 0, vertical: 0.5, rows: 25, showing: [.init(index: 0, label: "Row 0")]),
                resolved: .init(ref: 2, effect: .pressed), evidence: .init(ref: 2, change: .value), openedContainer: 10,
                disturbed: [.init(invariant: .windowOrder, repaired: true), .init(invariant: .keyWindow, repaired: false)])), .failure(.noChangeSeen),
        .success(.init(proof: .delivered, route: .window(number: 101), inputDelivery: .init(posted: 2, processReceipt: true, receivedEvent: 2, uncertain: false))),
        .success(.init(proof: .accepted, pasteboardPreparation: 41)), .failure(.cancelled)
    ]
    return .init(
        outcomes: performed + steps.dropFirst(performed.count).map { _ in .success(.init(proof: .skipped, blockedBy: performed.count - 1)) },
        state: .running(.init(status: .launching, active: true, windows: [], usage: nil, statusItems: nil)), diagnosis: nil,
        written: .success([URL(filePath: "/tmp/saved.txt", directoryHint: .notDirectory)]), pasteboard: .failure(.refused), pasteboardChange: .init(before: 40, after: 43, attribution: .unknown),
        frames: .failure(.disabled), released: [.unanswered])
}

private func encodedValue(_ value: some Encodable, using encoder: JSONEncoder) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: encoder.encode(value)) }

private func observedControl(
    ref: Int, locator: Locator, kind: Control.Kind, role: NSAccessibility.Role, frame: CGRect? = nil, value: AttributeValue<Int>? = nil, options: [Control.Option]? = nil, shortcut: KeyChord? = nil
) -> Control {
    Control(
        ref: ref, locator: locator, kind: kind, role: role, subrole: nil, presentation: .init(label: nil, labels: nil, section: nil, help: nil, frame: frame),
        interaction: .init(
            value: value, valueDescription: nil, composing: nil, enabled: nil, focused: nil, selected: nil, options: options, range: nil, orientation: nil, opens: nil, opensPopup: nil, popup: nil,
            expanded: nil, actions: nil, alternateUIVisible: nil, invalid: nil, required: nil, current: nil), menu: .init(mark: nil, shortcut: shortcut, separated: nil, alternate: nil),
        collection: .init(level: nil, index: nil, parent: nil, disclosedBy: nil, total: nil, sort: nil, column: nil, scroll: nil),
        text: .init(placeholder: nil, selectedTextRanges: nil, numberOfCharacters: nil, insertionPointLineNumber: nil, runs: nil), sources: .init())
}

private func observedContainer(
    ref: Int, locator: Locator, kind: Container.Kind, document: URL? = nil, frame: CGRect? = nil, modal: Bool = false, prompting: Bool = false, truncated: Bool = false, controls: [Control] = []
) -> Container {
    Container(
        ref: ref, locator: locator, kind: kind, title: nil, help: nil, document: document, edited: nil, fullScreen: nil, minimized: nil, loaded: nil, loadingProgress: nil, window: nil, frame: frame,
        layer: nil, closed: false, modal: modal, prompting: prompting, focused: nil, parent: nil, default: nil, cancel: nil, close: nil, windowButtons: nil, text: [], textSources: [], runs: nil,
        truncated: truncated, opaque: false, controls: controls)
}

private let changes: [InstanceEvent.Change] = [
    .started(identifier: "com.apple.TextEdit", name: "TextEdit", url: URL(filePath: "/System/Applications/TextEdit.app", directoryHint: .notDirectory)),
    .opened(container: 1, kind: .dialog, title: "Save", text: ["Save changes?"], buttons: [.init(ref: 2, label: "Save")]), .closed(container: 1, kind: .dialog, title: "Save", front: "win:0"),
    .prompting(
        container: 1, kind: .prompt, title: "Password", text: ["Enter password"], answers: [.init(ref: 2, label: "Unlock")], default: 2, cancel: 3, close: 4, secure: .init(ref: 5, label: "Password"),
        activation: .foreground), .consenting(granted: true), .focused(control: 2, kind: .text), .value(control: 2, kind: .text, value: .text(value: "hello")),
    .selection(control: 3, kind: .choice, evidence: .marked), .hidden(hidden: true), .status(status: .responding), .announced(text: "Saved", priority: .high),
    .reported(report: CrashReport(url: URL(filePath: "/Library/Logs/DiagnosticReports/TextEdit.ips", directoryHint: .notDirectory), kind: .spin, date: eventDate, pid: 42)),
    .sampled(report: URL(filePath: "/tmp/sample.txt", directoryHint: .notDirectory)), .exited(termination: .init(exit: .unobserved(nil), report: .pending))
]

// --- [TESTS] ---------------------------------------------------------------------------

struct ProtocolTests {

    // --- [INSTALLATIONS]

    @Test(.temporaryFolder) func aListingReadsACopyAgainOnlyWhereItsLastReadingIsIncomplete() async throws {
        let folder = try TemporaryFolder.current.url
        let copies = try ["Canvas", "Easel"].map { name in
            let contents = folder.appending(components: "\(name).app", "Contents", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            try PropertyListEncoder().encode(["CFBundleIdentifier": "com.example.\(name)"]).write(to: contents.appending(component: "Info.plist"))
            return try Installation(at: contents.deletingLastPathComponent())
        }
        let (canvas, easel) = (copies[0], copies[1])
        let reads = Recorded<URL>()
        func listed(reusing previous: [URL: ClaimedInstallation] = [:]) async throws -> [ClaimedInstallation] {
            let summaries = try await ClaimedInstallation.summaries(.init(installations: copies, unreadable: []), reusing: previous) { installation, _ async throws(ApplicationError) in
                reads.append(installation.url)
                return Installation.Metadata(installation: installation, scriptable: installation == easel ? .failure(.refused) : .success(true), quarantine: .success(nil), appIntents: nil)
            }
            return summaries.installations
        }
        let first = try await listed()
        expectNoDifference(first.map(\.metadata.installation), copies)
        expectNoDifference(Set(reads.elements), [canvas.url, easel.url])
        let again = try await listed(reusing: Dictionary(uniqueKeysWithValues: first.map { row in (row.metadata.installation.url, row) }))
        expectNoDifference(again.map(\.metadata.installation), copies)
        expectNoDifference(Array(reads.elements.dropFirst(2)), [easel.url])
    }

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
        let mode = try read(AutomationRequest.CaptureMode.self, #"{"_tag":"recording","keyFrameLimit":4,"duration":1500}"#)
        let length: Duration? =
            switch mode {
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

    @Test(arguments: try RecordedMessages.recorded.get().requests + [["method": .string("subscribe")]]) func replaysRPCRequestsAndReturnsInspectionAndActionEvidence(
        raw: [String: JSONValue]
    ) async throws {
        let method = try #require(raw["method"]?.string)
        let envelope: [String: JSONValue] = ["jsonrpc": .string("2.0"), "id": .string("recorded"), "method": .string(method)].merging(raw["params"].map { ["params": $0] } ?? [:]) { _, latest in latest
        }
        let message = try JSONEncoder().encode(JSONValue.object(envelope))
        let (replies, reply) = AsyncStream<Data>.makeStream()
        try await confirmation("Decoded \(method)") { decoded in
            defer { reply.finish() }
            try await Server(on: .messages([message].async, write: { reply.yield($0) }), onDrop: { failure in Issue.record(failure) }) { (request: AutomationRequest) in
                decoded()
                return try replyToDecodedRequest(method, request)
            }.run()
        }
        let expected: JSONValue =
            switch (method, raw["params"]?["query"]?["inspection"]) {
            case ("query", .some), ("act", _): try #require(RecordedMessages.recorded.get().responses.first { $0["method"] == .string(method) }?["result"])
            default: .null
            }
        let frames = await Array(replies)
        expectNoDifference(try frames.map { try JSONDecoder().decode(JSONValue.self, from: $0) }, [.object(["jsonrpc": .string("2.0"), "id": .string("recorded"), "result": expected])])
    }

    // --- [RESPONSES]

    @Test func writesRoutesActivationsAndPasteboardContentWithCaseAsTag() throws {
        expectNoDifference(
            try written([InputRoute.accessibility, .window(number: 41), .focused(number: 7)]), #"[{"_tag":"accessibility"},{"_tag":"window","number":41},{"_tag":"focused","number":7}]"#)
        expectNoDifference(try written([ApplicationSession.ActivationState.foreground, .background]), #"[{"_tag":"foreground"},{"_tag":"background"}]"#)
        expectNoDifference(try written([Automation::Pasteboard.Content.text(value: "copied"), .withheld]), #"[{"_tag":"text","value":"copied"},{"_tag":"withheld"}]"#)
    }

    @Test(
        arguments: [
            (nil, nil, [.accessibility, .window, .focused]), (nil, .window, [.accessibility, .window]), (.source, .accessibility, [.source, .accessibility]), (.window, .window, [.window]),
            (.focused, .window, [])
        ] as [(InputRoute.Kind?, InputRoute.Kind?, [InputRoute.Kind])]) func triesNoRouteOutsideTheOnesAllowed(first: InputRoute.Kind?, last: InputRoute.Kind?, routes: [InputRoute.Kind])
    { expectNoDifference(Array(InputRoute.Kind.allowed(from: first, through: last)), routes) }

    @Test func writesEachInstanceEventAsTheClientReadsIt() throws {
        let process = try #require(ProcessInstance(rawValue: "42@1700000000"))
        let events: [Result<InstanceEvent, AutomationError>] =
            changes.enumerated().map { index, change in .success(InstanceEvent(instance: process, sequence: index + 1, at: eventDate, change: change)) } + [.failure(.disabled)]
        let recorded = try RecordedMessages.recorded.get().pushes.filter { $0["_tag"] == .string("changed") }.map { push in try #require(push["read"]) }
        let encoder = JSONEncoder(outputFormatting: .withoutEscapingSlashes, dateEncodingStrategy: .fractionalISO8601)
        expectNoDifference(try JSONDecoder().decode([JSONValue].self, from: encoder.encode(events.map(EncodedResult.init))), recorded)
    }

    @Test func writesObservedSnapshotsAsTheClientReadsThem() throws {
        let process = try #require(ProcessInstance(rawValue: "42@1700000000"))
        let scope = try #require(UUID(uuidString: "00000000-0000-4000-8000-000000000042"))
        let mainLocator = Locator(steps: [.init(role: .element(.window), key: .identifier(value: "main"))])
        let ok = observedControl(
            ref: 1, locator: Locator(steps: mainLocator.steps + [.init(role: .element(.button), key: .identifier(value: "ok"))]), kind: .action, role: .button,
            frame: CGRect(x: 10, y: 20, width: 80, height: 28), shortcut: KeyChord(.code(Key.unmappedCode), [.command]))
        let show = observedControl(
            ref: 2, locator: Locator(steps: mainLocator.steps + [.init(role: .element(.checkBox), key: .identifier(value: "show"))]), kind: .toggle, role: .checkBox, value: .bool(value: true),
            shortcut: KeyChord(.code(Key.unmappedCode), []))
        let units = observedControl(
            ref: 3, locator: Locator(steps: mainLocator.steps + [.init(role: .element(.popUpButton), key: .identifier(value: "units"))]), kind: .choice, role: .popUpButton,
            value: .text(value: "Millimeters"), options: [.init(label: "Inches", ref: 10, help: nil), .init(label: "Millimeters", ref: 11, help: nil)])
        let saveLocator = Locator(steps: mainLocator.steps + [.init(role: .element(.sheet), key: .identifier(value: "save"))])
        let firstDocument = URL(filePath: "/tmp/work/draft.canvas", directoryHint: .notDirectory)
        let secondDocument = URL(filePath: "/tmp/work/Blue Harbor.CANVAS", directoryHint: .notDirectory)
        let remoteDocument = try #require(URL(string: "https://example.com/Review.PDF"))
        let openedAt = Date(timeIntervalSince1970: 1_775_044_800)

        var reports = SessionRegistry.Reports()
        try [false, true].forEach { flag in
            let main = observedContainer(
                ref: 0, locator: mainLocator, kind: .window, document: firstDocument, frame: CGRect(x: 0, y: 0, width: 800, height: 600), modal: flag, truncated: flag, controls: [ok, show, units])
            let other = observedContainer(ref: 1, locator: Locator(steps: [.init(role: .element(.window), key: .identifier(value: "other"))]), kind: .window, document: secondDocument)
            let save = observedContainer(ref: 2, locator: saveLocator, kind: .sheet, document: remoteDocument, modal: true, prompting: true)
            let open: OrderedDictionary<Int, Container> = [0: main, 1: other, 2: save]
            let observation = try InterfaceSnapshot(main, in: open, build: nil, opener: nil, opened: openedAt, at: eventDate, locator: { _ in mainLocator })
            let snapshot = ApplicationSession.SessionSnapshot(
                instance: process, identifier: "com.apple.TextEdit", language: "en", observation: observation, user: .init(username: "alice", fullName: "Alice Doe", homedir: "/Users/alice"))
            _ = reports.append(.observation(snapshot), referenceScope: scope)
        }
        let encoder = JSONEncoder(outputFormatting: .withoutEscapingSlashes, dateEncodingStrategy: .fractionalISO8601)
        let encoded = try reports.notifications.map { notification in try encodedValue(notification, using: encoder) }
        let recorded = try RecordedMessages.recorded.get().pushes.filter { $0["_tag"] == .string("observed") }.map(JSONValue.object)
        expectNoDifference(encoded, recorded)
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
