internal import AccessibilityControl
internal import AppKit
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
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

// --- [FIXTURES] ------------------------------------------------------------------------

private let eventDate = Date(timeIntervalSince1970: 1_775_046_896.789)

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

private struct RecordedMessages: Decodable {
    static let recorded = Result { try JSONDecoder().decode(Self.self, from: Data(contentsOf: try #require(Bundle.module.url(forResource: "server-messages", withExtension: "json")))) }

    let requests: [[String: JSONValue]]
    let responses: [JSONValue]
    let pushes: [JSONValue]
    let failures: [JSONValue]

    func results(for method: String) -> [JSONValue] { responses.filter { $0["method"] == .string(method) }.compactMap { $0["result"] } }
    func notifications(_ tag: String) -> [JSONValue] { pushes.filter { $0["_tag"] == .string(tag) } }
}

private func pagedInspection(withReferenceErrors: Bool = false) throws -> InterfaceQuery.Results {
    let session = try #require(UUID(uuidString: "550e8400-e29b-41d4-a716-446655440000"))
    let root = ElementReference.bound(.init(session: session, slot: 0))
    let child = ElementReference.bound(.init(session: session, slot: 1))
    let bindings = [1: child]
    let children = AttributeValue<Int>.list(values: [.element(id: 1), .element(id: 8), .malformed])
    let page = ElementSnapshot<Int>.Field(name: .children, observation: .value(children), count: 10, offset: 2, referenceErrors: withReferenceErrors ? [1: .absent] : [:])
    let edge = InterfaceQuery.Results.Field(page, limit: 3).bind(bindings)
    func unresolved() -> InterfaceQuery.Results {
        let nested = AttributeValue<Int>.list(values: [.element(id: 1), .null, .malformed, .element(id: 8)])
        let rows = ElementSnapshot<Int>.Field(name: .rows, observation: .value(.list(values: [nested])), count: 10, offset: 9, referenceErrors: [3: .notOpen])
        let text = AttributeValue<Int>.attributedText(value: .init("Visit", runs: [.init(range: 0..<5, attributes: [.init("AXDetails"): .truncated])]))
        let value = ElementSnapshot<Int>.Field(name: .value, observation: .value(text), truncated: true)
        let match = InterfaceQuery.Results.Match(reference: root, attributes: [InterfaceQuery.Results.Field(value, limit: 3).bind(bindings)], metadata: nil)
        let node = InterfaceQuery.Inspection.Result.Node(
            reference: root, depth: 0, source: .element, frame: nil, attributes: [InterfaceQuery.Results.Field(rows, limit: 3).bind(bindings)], edges: [edge], actions: nil,
            parameterizedAttributes: nil, limits: [.array], error: nil)
        return .init(matches: [match], visited: 1, limits: [.array], inspection: .init(root: root, nodes: [node], unbound: 0, xml: nil))
    }
    func inspected() -> InterfaceQuery.Results {
        let fields: [(NSAccessibility.Attribute, AttributeValue<Int>)] = [
            (.parent, .element(id: 7)), (.index, .integer(value: Int.max)),
            (.value, .attributedText(value: .init("Visit", runs: [.init(range: 0..<5, attributes: [.init("AXAttachment"): .element(id: 8), .init("AXDetails"): .truncated])])))
        ]
        let metadata = ElementMetadata(
            actions: .success([.press, .showMenu]), descriptions: [.press: .success(nil), .showMenu: .failure(.unanswered)], attributeNames: .success([.children, .value]),
            writability: [.value: .success(false)])
        let match = InterfaceQuery.Results.Match(
            reference: root, attributes: fields.map { name, value in InterfaceQuery.Results.Field<Int>(.init(name: name, observation: .value(value)), limit: 3).bind(bindings) }, metadata: metadata)
        let nodes: [InterfaceQuery.Inspection.Result.Node] = [
            .init(
                reference: root, depth: 0, source: .element, frame: nil, attributes: match.attributes, edges: [edge], actions: match.actions,
                parameterizedAttributes: EncodedResult(Result<[String], AutomationError>.failure(.refused)), limits: [.array], error: nil, attributeNames: match.attributeNames,
                writability: match.writability),
            .init(
                reference: child, depth: 1, source: .recovered, frame: nil, attributes: [.init(name: "AXValue", observation: .read(.malformed))], edges: [], actions: nil, parameterizedAttributes: nil,
                limits: [], error: nil)
        ]
        return .init(matches: [], visited: 2, limits: [.results, .array], inspection: .init(root: root, nodes: nodes, unbound: 2, xml: #"<hierarchy root="0" visited="2"/>"#))
    }
    return withReferenceErrors ? unresolved() : inspected()
}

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

func observedControl(
    ref: Int, named name: String, in container: Locator, kind: Control.Kind, role: NSAccessibility.Role, frame: CGRect? = nil, value: AttributeValue<Int>? = nil, options: [Control.Option]? = nil,
    shortcut: KeyChord? = nil
) -> Control {
    Control(
        ref: ref, locator: container.appending(.init(role: .element(role), key: .identifier(value: name))), kind: kind, role: role, subrole: nil,
        presentation: .init(label: nil, labels: nil, section: nil, help: nil, frame: frame),
        interaction: .init(
            value: value, valueDescription: nil, composing: nil, enabled: nil, focused: nil, selected: nil, options: options, range: nil, orientation: nil, opens: nil, opensPopup: nil, popup: nil,
            expanded: nil, actions: nil, alternateUIVisible: nil, invalid: nil, required: nil, current: nil), menu: .init(mark: nil, shortcut: shortcut, separated: nil, alternate: nil),
        collection: .init(level: nil, index: nil, parent: nil, disclosedBy: nil, total: nil, sort: nil, column: nil, scroll: nil),
        text: .init(placeholder: nil, selectedTextRanges: nil, numberOfCharacters: nil, insertionPointLineNumber: nil, runs: nil), sources: .init())
}

func observedContainer(
    ref: Int, locator: Locator, kind: Container.Kind, document: URL? = nil, frame: CGRect? = nil, modal: Bool = false, parent: Int? = nil, truncated: Bool = false, controls: [Control] = []
) -> Container {
    Container(
        ref: ref, locator: locator, kind: kind, title: document?.lastPathComponent, help: nil, document: document, edited: nil, fullScreen: nil, minimized: nil, loaded: nil, loadingProgress: nil,
        window: nil, frame: frame, layer: nil, closed: false, modal: modal, prompting: kind == .sheet && modal, focused: nil, parent: parent, default: nil, cancel: nil, close: nil, windowButtons: nil,
        text: [], textSources: [], runs: nil, truncated: truncated, opaque: false, controls: controls)
}

private func written(_ value: some Encodable) throws -> String {
    let encoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes])
    return String(decoding: try encoder.encode(value), as: UTF8.self)
}

private func read<Value: Decodable>(_: Value.Type, _ text: String) throws -> Value { try JSONDecoder().decode(Value.self, from: Data(text.utf8)) }

private func replyToDecodedRequest(_ method: String, params: JSONValue?, request: AutomationRequest) throws -> Server.Response {
    switch (method, request) {
    case ("subscribe", .subscribe), ("installations", .installations(name: "Finder")), ("pasteboard", .pasteboard(content: true)): break
    case ("release", .release(let process)), ("activate", .activate(let process)), ("watch", .watch(let process, mode: .active)): expectNoDifference(process.rawValue, "42@1700000000")
    case ("interface", .interface(let process, scope: .rows(ref: 3, from: 0, count: 25), known: let known?)):
        expectNoDifference(process.rawValue, "42@1700000000")
        expectNoDifference(known.build, "2026.1")
        #expect(known.containers.isEmpty)
        expectNoDifference(known.labels, ["Save"])
    case ("screen", .screen(longestSide: let side?)): #expect(side.rawValue == 1024)
    case ("capture", .capture(let process, .element(ref: .control(9)), longestSide: nil, mode: .recording(let limit, let duration, let movie?, nil, nil, nil))):
        expectNoDifference(process.rawValue, "42@1700000000")
        #expect(limit.rawValue == 6)
        expectNoDifference(duration.duration, .milliseconds(1500))
        expectNoDifference(movie.absoluteString, "file:///tmp/capture.mov")
    case ("capture", .capture(let process, .region(let frame, nil), longestSide: let side?, mode: .still(let labels, true?, true?, let style?, let policy?))):
        expectNoDifference(process.rawValue, "42@1700000000")
        expectNoDifference(frame, CGRect(x: 0, y: 0, width: 1920, height: 1080))
        expectNoDifference(labels.map(\.frame), Array(repeating: CGRect(x: 10, y: 20, width: 100, height: 40), count: 2))
        #expect(side.rawValue == 1440)
        expectNoDifference(labels.map(\.label), ["Submit", "2"])
        expectNoDifference(labels.map(\.window), [nil, 101])
        expectNoDifference(style.fillColor.components, [0.5, 0.25, 0, 0.75])
        expectNoDifference(style.textColor.components, [1, 1, 0, 1])
        #expect(style.fontSize == 17)
        #expect(policy.margin == 0)
        #expect(policy.maxConcurrent == 3)
        #expect(policy.instructions == "Name each tool")
    case ("installation", .installation(let url)): expectNoDifference(url.absoluteString, "file:///System/Applications/TextEdit.app")
    case ("installationsOpening", .installationsOpening(let document)): expectNoDifference(document.absoluteString, "file:///tmp/notes.txt")
    case ("intern", .intern(let process, locators: let locators)):
        expectNoDifference(process.rawValue, "42@1700000000")
        expectNoDifference(locators, try [Locator().appending(.window, matching: .identifier("toolbar")), Locator().appending(.menuItem, matching: .label("saveas"))])
    case ("query", .query(let process, .select(let selection))):
        expectNoDifference(process.rawValue, "42@1700000000")
        #expect(diff(selection.root, .window(id: 317)) == nil)
        #expect(diff(selection.candidates, .root) == nil)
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
        expectNoDifference(inspection.attributes, [.parent, .index, .value])
        expectNoDifference(inspection.relationships, [.children])
        expectNoDifference(inspection.maxArrayCount, 3)
        expectNoDifference(inspection.arrayOffsets, [.children: 2])
        expectNoDifference(inspection.details, [.attributeNames, .actionDescriptions, .parameterizedAttributes])
        expectNoDifference(inspection.checkingSettable, [.value])
        expectNoDifference(inspection.xml, .unprotected)
        return try .value(pagedInspection())
    case ("launch", .launch(let url, let documents, let arguments, let environment, let new, let parameters, let process, let activate, let within?, nil)):
        let opening = params?["new"] == .bool(true)
        expectNoDifference(url.absoluteString, "file:///System/Applications/TextEdit.app")
        expectNoDifference(params?["new"], .bool(new))
        expectNoDifference(process?.rawValue, opening ? nil : "42@1700000001")
        expectNoDifference(activate, !opening)
        expectNoDifference(documents.map(\.absoluteString), opening ? ["file:///tmp/notes.txt"] : ["file:///tmp/outline.rtf"])
        expectNoDifference(arguments, opening ? ["--clean"] : [])
        expectNoDifference(environment, opening ? ["LANG": "en_US.UTF-8"] : [:])
        expectNoDifference(parameters["mode"]?.text, opening ? "readOnly" : "editing")
        expectNoDifference(within.duration, .milliseconds(opening ? 2450 : 3650))
    case ("act", .act(let process, steps: let steps, record: let recording?, observe: let observe?, through: .window, batch: .independent)):
        expectNoDifference(process.rawValue, "42@1700000000")
        expectNoDifference(steps.map(\.from), [.accessibility, .window, .accessibility, nil, nil, nil, nil, nil, nil])
        expectNoDifference(steps.map(\.target), [nil, nil, .control(7), .control(12), .control(11), .control(12), .control(12), .control(12), nil])
        expectNoDifference(recording.source, .windows(numbers: [101]))
        #expect(recording.keyFrameLimit.rawValue == 4)
        #expect(recording.longestSide?.rawValue == 1280)
        expectNoDifference(observe, [.files, .pixels, .pasteboard])
        return .value(performedAction(for: steps))
    case ("quit", .quit(let process, mode: .discarding, within: let limit?)):
        expectNoDifference(process.rawValue, "42@1700000000")
        expectNoDifference(limit.duration, .seconds(5))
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

// --- [TESTS] ---------------------------------------------------------------------------

struct AutomationServerTests {

    // --- [INSTALLATIONS]

    private func installation(_ name: String, malformedClaim: Bool = false) throws -> Installation {
        let folder = try TemporaryFolder.current.url.appending(components: "\(name).app", "Contents", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var fields = ["CFBundleIdentifier": "com.example.\(name)"]
        fields["AutomationServerClaim"] = malformedClaim ? "invalid" : nil
        try PropertyListEncoder().encode(fields).write(to: folder.appending(component: "Info.plist"))
        return try Installation(at: folder.deletingLastPathComponent())
    }

    @Test(.temporaryFolder) func aListingRetriesOnlyIncompleteAndChangedCopiesAndDropsDepartedOnes() async throws {
        let (canvas, easel, ink) = try (installation("Canvas"), installation("Easel"), installation("Ink"))
        let copies = [canvas, easel, ink]
        let unreadable = try installation("Other", malformedClaim: true)
        let opening = Installation.Listing(installations: copies + [unreadable], unreadable: [])
        let updated = Installation.Listing(installations: copies, unreadable: [], refreshes: [easel.url: 3])
        let ready = Dictionary(uniqueKeysWithValues: copies.map { copy in (copy.url, Deferred<Void, Never>()) })
        let (summaries, details) = (Recorded<URL>(), Recorded<URL>())
        let intents: [Installation.AppIntent] = [
            .init(identifier: "OpenDocument", title: "Open Document", openAppWhenRun: true, supportedModes: [.immediate, .deferred], parameters: [.init(name: "file", isOptional: false)]),
            .init(identifier: "InspectDocument", title: nil, openAppWhenRun: nil, supportedModes: [], parameters: [])
        ]
        let origin = try #require(URL(string: "https://example.com/downloads"))
        let data = try #require(URL(string: "https://cdn.example.com/TextEdit.dmg"))
        let quarantine = Recorded<Quarantine>()
        @Sendable func metadata(_ copy: Installation, _ detail: Bool) async throws(ApplicationError) -> Installation.Metadata {
            _ = await ready[copy.url]?.wait()
            (detail ? details : summaries).append(copy.url)
            return .init(
                installation: copy, scriptable: copy == ink ? .failure(.refused) : .success(copy == canvas ? nil : false), quarantine: .success(copy == easel ? quarantine.elements.last : nil),
                appIntents: detail ? .success(intents) : nil)
        }
        let executor = ManualExecutor()
        let load = Task(executorPreference: executor) { try await ClaimedInstallation.summaries(opening, defaultURL: easel.url, read: metadata) }
        executor.runUntilIdle()
        copies.reversed().forEach { copy in
            ready[copy.url]?.resolve()
            executor.runUntilIdle()
        }
        executor.release()
        let first = try await load.value
        expectNoDifference(first.installations.map(\.metadata.installation), copies)
        expectNoDifference(first.preferred, easel.url)
        #expect(first.unreadable.map { error in error.is(\.foundation) } == [true])
        expectNoDifference(first.reusable[easel.url]?.metadata.quarantine, .success(nil))
        expectNoDifference(first.installations.map(\.metadata.scriptable), [.success(nil), .success(false), .failure(.refused)])
        expectNoDifference(Set(first.reusable.keys), [canvas.url, easel.url])
        expectNoDifference(summaries.elements.map(\.absoluteString).sorted(), copies.map(\.url.absoluteString))
        #expect(details.elements.isEmpty)
        quarantine.append(
            .init(type: .webDownload, agentName: "Safari", agentBundleIdentifier: "com.apple.Safari", timeStamp: Date(timeIntervalSince1970: 1_775_044_800), originURL: origin, dataURL: data))
        let again = try await ClaimedInstallation.summaries(updated, defaultURL: easel.url, reusing: first.reusable, read: metadata)
        expectNoDifference(again.installations.map(\.metadata.installation), copies)
        #expect(again.unreadable.isEmpty)
        expectNoDifference(summaries.elements.dropFirst(copies.count).map(\.absoluteString).sorted(), [easel.url.absoluteString, ink.url.absoluteString])
        let listed = summaries.elements
        let remaining = try await ClaimedInstallation.summaries(updated.filter { $0 != easel }, defaultURL: easel.url, reusing: again.reusable, read: metadata)
        #expect(remaining.preferred == nil)
        expectNoDifference(remaining.installations.map(\.metadata.installation), [canvas, ink])
        expectNoDifference(Set(remaining.reusable.keys), [canvas.url])
        let detail = try await ClaimedInstallation(easel, includingAppIntents: true, read: metadata)
        let recorded = try RecordedMessages.recorded.get()
        let expected = try #require(recorded.results(for: "installation").first?["appIntents"])
        let source = try #require(recorded.results(for: "installations").first?["installations"]?.array?.first?["quarantine"])
        let encoder = JSONEncoder(dateEncodingStrategy: .fractionalISO8601)
        let encoded = try JSONValue(encoding: detail, using: encoder)
        expectNoDifference(encoded["appIntents"], expected)
        expectNoDifference(encoded["quarantine"], source)
        try FileManager.default.removeItem(at: easel.url)
        expectNoDifference(try JSONValue(encoding: detail, using: encoder), encoded)
        #expect(try JSONValue(encoding: easel)["scriptable"] == nil)
        #expect(try JSONValue(encoding: updated)["refreshes"] == nil)
        let rows = try #require(JSONValue(encoding: again.installations, using: encoder).array)
        #expect(rows.allSatisfy { row in row["appIntents"] == nil })
        let stored = try #require(rows.first { $0["identifier"] == .string(easel.identifier) })
        expectNoDifference(stored["quarantine"], source)
        expectNoDifference(stored["scriptable"], .bool(false))
        expectNoDifference(rows.last?["unreadable"]?.array?.first?["reason"], .string("refused"))
        expectNoDifference(summaries.elements, listed + [ink.url])
        expectNoDifference(details.elements, [easel.url])
    }

    enum Interruption: CaseIterable { case cancelled, replaced, moved }

    @Test(.temporaryFolder, .timeLimit(.minutes(1)), arguments: Interruption.allCases) func aListingCannotPublishMetadataAfterCancellationReplacementOrMove(_ interruption: Interruption) async throws {
        let copy = try installation("Held")
        let listing = Installation.Listing(installations: [copy], unreadable: [])
        let (entered, release) = (Deferred<Void, Never>(), Deferred<Void, Never>())
        let loading = Task {
            try await ClaimedInstallation.summaries(listing, defaultURL: copy.url) { copy, detail async throws(ApplicationError) in
                entered.resolve()
                _ = await release.wait()
                return try await copy.metadata(includingAppIntents: detail)
            }
        }
        defer {
            release.resolve()
            _ = await loading.result
        }
        try await entered.value()
        switch interruption {
        case .cancelled: loading.cancel()
        case .moved: try FileManager.default.moveItem(at: copy.url, to: copy.url.deletingLastPathComponent().appending(component: "Moved.app"))
        case .replaced:
            let file = copy.url.appending(components: "Contents", "Info.plist")
            try PropertyListEncoder().encode(["CFBundleIdentifier": "com.example.Replacement"]).write(to: file, options: .atomic)
        }
        release.resolve()
        switch interruption {
        case .cancelled: await #expect(throws: ApplicationError.cancelled) { try await loading.value }
        case .replaced, .moved:
            let result = try await loading.value
            #expect(result.installations.isEmpty)
            #expect(result.reusable.isEmpty)
            #expect(result.preferred == nil)
            expectNoDifference(result.unreadable, [.absent])
        }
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
            (#"{"_tag":"press","at":4}"#, .press(.press)), (#"{"_tag":"press","at":4,"action":"AXShowMenu"}"#, .press(.showMenu)), (#"{"_tag":"press","at":4,"action":"AXRaise"}"#, .press(.raise)),
            (#"{"_tag":"press","at":4,"to":"hi"}"#, .set(.text("hi"))), (#"{"_tag":"press","at":4,"range":{"location":2,"length":5}}"#, .select(.characters(2..<7))),
            (#"{"_tag":"press","at":4,"range":{"location":2,"length":5},"to":"hi"}"#, .replace(.characters(2..<7), with: "hi"))
        ] as [(String, ActionStep.Action)]) func aPressSetsSelectsOrReplacesByWhatItStates(text: String, action: ActionStep.Action) throws
    {
        let step = try read(ActionStep.self, text)
        expectNoDifference(step.target, .control(4))
        expectNoDifference(try JSONValue(encoding: step.target), .integer(4))
        #expect(diff(step.action, action) == nil)
    }

    @Test(arguments: [#"{"_tag":"press","at":4,"range":{"location":2,"length":5},"to":7}"#, #"{"_tag":"hold","modifiers":[],"hold":100}"#, #"{"_tag":"pointer","pointer":[10,20,0.5],"by":[0,3]}"#])
    func refusesAStepThatReplacesWithNoTextHoldsNothingOrScrollsWithAPen(text: String) { #expect(throws: DecodingError.self) { try read(ActionStep.self, text) } }

    @Test func aPointStatesPenDataByPositionOrByNameAndAScrollMayTurnInDepth() throws {
        let stroke = try read(ActionStep.self, #"{"_tag":"pointer","pointer":[10,20,0.5],"path":[{"at":[30,40],"pressure":0.75,"rotation":90}],"stylus":{"pointingDevice":"eraser","deviceID":7}}"#)
            .action[case: \.input]?.0
        let start = ActionStep.Sample(at: SIMD2(10, 20), pressure: 0.5)
        let end = ActionStep.Sample(at: SIMD2(30, 40), pressure: 0.75, rotation: 90)
        expectNoDifference(stroke?.path.map(\.point), [start, end])
        expectNoDifference(stroke?.stylus, .init(pointingDevice: .eraser, deviceID: 7))
        let scroll = try read(ActionStep.self, #"{"_tag":"pointer","pointer":[10,20],"by":[0,-3,5]}"#)
        expectNoDifference(scroll.action[case: \.input]?.0.contact, .wheel(by: SIMD3(0, -3, 5), unit: .pixel))
    }

    @Test func aRecordingLastsTheMillisecondsItStatesAtTheFrameRateItAllows() throws {
        let mode = try read(AutomationRequest.CaptureMode.self, #"{"_tag":"recording","keyFrameLimit":4,"duration":1500,"maxFrameRate":24}"#)
        let timing: (length: Duration, maxFrameRate: Double?)? =
            switch mode {
            case .recording(_, let duration, _, _, _, let maxFrameRate): (duration.duration, maxFrameRate)
            case .still: nil
            }
        expectNoDifference(timing?.length, .milliseconds(1500))
        expectNoDifference(timing?.maxFrameRate, 24)
    }

    @Test(arguments: [
        #""annotationStyle":{"fontSize":0}"#, #""annotationStyle":{"fillColor":{"red":1,"green":0,"blue":0,"alpha":2}}"#, #""annotationStyle":{"textColor":{"red":1,"blue":1}}"#,
        #""labelPolicy":{"margin":-1}"#, #""labelPolicy":{"maxConcurrent":0}"#, #""labelPolicy":{"maxWords":0}"#
    ]) func refusesInvalidStillOptions(_ field: String) { #expect(throws: DecodingError.self) { try read(AutomationRequest.CaptureMode.self, #"{"_tag":"still","annotations":[],\#(field)}"#) } }

    @Test(arguments: [
        (#"{"_tag":"files","urls":["file:///Users/jane/a.png"]}"#, Automation::Pasteboard.Content.files(urls: [URL(filePath: "/Users/jane/a.png", directoryHint: .notDirectory)])),
        (#"{"_tag":"image","data":"AQIDBA=="}"#, .image(data: Data([1, 2, 3, 4]))), (#"{"_tag":"styled","html":"<b>copied</b>","value":"copied"}"#, .styled(value: "copied", html: "<b>copied</b>"))
    ]) func readsAndWritesContentOfTheClipboardAlike(text: String, content: Automation::Pasteboard.Content) throws {
        let step = try read(ActionStep.self, #"{"_tag":"press","at":4,"to":\#(text)}"#)
        expectNoDifference(step.action[case: \.copy], content)
        expectNoDifference(try written(content), text)
        #expect(throws: DecodingError.self) { try read(ActionStep.self, #"{"_tag":"press","at":4,"to":\#(text),"range":"copied"}"#) }
    }

    @Test(arguments: try RecordedMessages.recorded.get().requests + [["method": .string("subscribe")]]) func replaysRPCRequestsAndReturnsInspectionAndActionEvidence(
        raw: [String: JSONValue]
    ) async throws {
        let method = try #require(raw["method"]?.string)
        let envelope = raw.merging(["jsonrpc": .string("2.0"), "id": .string("recorded")]) { _, fixed in fixed }
        let message = try JSONEncoder().encode(envelope)
        let (replies, reply) = AsyncStream<Data>.makeStream()
        try await confirmation("Decoded \(method)") { decoded in
            defer { reply.finish() }
            try await Server(on: .messages([message].async, write: { reply.yield($0) }), onDrop: { failure in Issue.record(failure) }) { (request: AutomationRequest) in
                decoded()
                return try replyToDecodedRequest(method, params: raw["params"], request: request)
            }.run()
        }
        let expected: JSONValue =
            switch (method, raw["params"]?["query"]?["inspection"]) {
            case ("query", .some), ("act", _): try #require(RecordedMessages.recorded.get().results(for: method).first)
            default: .null
            }
        let frames = await Array(replies)
        expectNoDifference(try frames.map { try JSONDecoder().decode(JSONValue.self, from: $0) }, [.object(["jsonrpc": .string("2.0"), "id": .string("recorded"), "result": expected])])
    }

    // --- [RESPONSES]

    @Test func aTruncatedMatchAndItsNestedReferencesKeepSeparateFailures() throws {
        let results = try RecordedMessages.recorded.get().results(for: "query").filter { $0["matches"]?.array?.isEmpty == false }
        expectNoDifference([try JSONValue(encoding: pagedInspection(withReferenceErrors: true))], results)
    }

    @Test func theSessionKeepsAnUnknownLockAndTheOwnerOfSecureInput() throws {
        let reads: [Result<LoginSession, AutomationError>] = [
            .success(.init(onConsole: true, locked: false, asleep: false)), .success(.init(onConsole: true, locked: false, asleep: false, secureInput: .init())),
            .success(.init(onConsole: true, locked: nil, asleep: false)), .success(.init(onConsole: false, locked: true, asleep: true, secureInput: .init(frontmostWhenEnabled: 4242))),
            .failure(.screenLocked)
        ]
        let sessions = try RecordedMessages.recorded.get().notifications("session")
        let expected = try sessions.map { session in try #require(session["read"]) }
        expectNoDifference(try JSONValue(encoding: reads.map(EncodedResult.init)), .array(expected))
    }

    @Test func aFailedMenuFrameKeepsActivationAndTheIndependentCleanupFailure() throws {
        let capture = CaptureResult<EncodedResult<Capture>>((frames: [.failure(.noBackingStore)], activation: .restored(back: true), restored: .refused))
        let reply = try JSONValue(encoding: capture)
        expectNoDifference(reply["frames"]?.array?.first?["$error"]?["reason"], .string("noBackingStore"))
        expectNoDifference(reply["activation"], .object(["_tag": .string("restored"), "back": .bool(true)]))
        expectNoDifference(reply["restored"]?["reason"], .string("refused"))
    }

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

    private func snapshot(partial: Bool) throws -> ApplicationSession.SessionSnapshot {
        let mainLocator = try Locator().appending(.window, matching: .identifier("main"))
        let ok = observedControl(
            ref: 1, named: "ok", in: mainLocator, kind: .action, role: .button, frame: CGRect(x: 110, y: 220, width: 80, height: 28), shortcut: KeyChord(.code(Key.unmappedCode), [.command]))
        let show = observedControl(ref: 2, named: "show", in: mainLocator, kind: .toggle, role: .checkBox, value: .bool(value: true), shortcut: KeyChord(.code(Key.unmappedCode), []))
        let units = observedControl(
            ref: 3, named: "units", in: mainLocator, kind: .choice, role: .popUpButton, value: .text(value: "Millimeters"),
            options: [.init(label: "Inches", ref: 10, help: nil), .init(label: "Millimeters", ref: 11, help: nil)])
        let saveLocator = try mainLocator.appending(.sheet, matching: .identifier("save"))
        let firstDocument = URL(filePath: "/tmp/work/draft.canvas", directoryHint: .notDirectory)
        let secondDocument = URL(filePath: "/tmp/work/Blue Harbor.CANVAS", directoryHint: .notDirectory)
        let remoteDocument = try #require(URL(string: "https://example.com/Review.PDF"))
        let openedAt = Date(timeIntervalSince1970: 1_775_044_800)

        let main = observedContainer(
            ref: 0, locator: mainLocator, kind: .window, document: firstDocument, frame: CGRect(x: 100, y: 200, width: 800, height: 600), modal: partial, truncated: partial,
            controls: [ok, show, units])
        let other = observedContainer(ref: 1, locator: try Locator().appending(.window, matching: .identifier("other")), kind: .window, document: secondDocument)
        let preview = observedContainer(ref: 2, locator: try Locator().appending(.window, matching: .identifier("preview")), kind: .window, document: remoteDocument)
        let copy = observedContainer(ref: 3, locator: try Locator().appending(.window, matching: .identifier("copy")), kind: .window, document: firstDocument)
        let save = observedContainer(ref: 4, locator: saveLocator, kind: .sheet, modal: true, parent: main.ref)
        let open: OrderedDictionary<Int, Container> = [0: main, 1: other, 2: preview, 3: copy, 4: save]
        let observation = try InterfaceSnapshot(main, in: open, build: nil, opener: nil, opened: openedAt, at: eventDate, locator: { _ in mainLocator })
        #expect(observation.title == nil)
        expectNoDifference(Array(observation.documentExtensions), ["canvas", "pdf"])
        return ApplicationSession.SessionSnapshot(
            instance: Self.process, identifier: "com.apple.TextEdit", language: "en", observation: observation, user: .init(username: "alice", fullName: "Alice Doe", homedir: "/Users/alice"))
    }

    private func notifications(observations: [Bool], changes: [ApplicationSession.Message]) throws -> [any Encodable & Sendable] {
        let scope = try #require(UUID(uuidString: "00000000-0000-4000-8000-000000000042"))
        var reports = SessionRegistry.Reports()
        try observations.forEach { partial in
            let observation = try snapshot(partial: partial)
            reports.append(.observation(observation), referenceScope: scope)
        }
        changes.forEach { change in reports.append(change, referenceScope: scope) }
        return reports.notifications
    }

    private static let process = ProcessInstance(pid: 42, started: 1_700_000_000)
    private static let events = changes.enumerated().map { index, change in ApplicationSession.Message.event(InstanceEvent(instance: process, sequence: index + 1, at: eventDate, change: change)) }

    @Test func writesEachScopedChangeAndObservationAsTheClientReadsIt() throws {
        let batch = try notifications(observations: [false, true], changes: Self.events + [.failure(.disabled)])
        let encoder = JSONEncoder(outputFormatting: .withoutEscapingSlashes, dateEncodingStrategy: .fractionalISO8601)
        let encoded = try batch.map { notification in try JSONValue(encoding: notification, using: encoder) }
        let recorded = try RecordedMessages.recorded.get()
        expectNoDifference(encoded, recorded.notifications("changed") + recorded.notifications("observed"))
    }

    @Test(.timeLimit(.minutes(1))) func writesSubscriptionItemsInWireOrderAndFinishesWithNull() async throws {
        let batches: [[any Encodable & Sendable]] = [
            [LoginSession(onConsole: true, locked: false, asleep: false, secureInput: .init(frontmostWhenEnabled: 4242)), LoginSession(onConsole: false, locked: true, asleep: false)],
            try notifications(observations: [false], changes: [.failure(.disabled), Self.events[0]])
        ]
        let (requests, request) = AsyncStream<Data>.makeStream()
        let (replies, reply) = AsyncStream<Data>.makeStream()
        async let serving: Void = { () async throws in
            defer { reply.finish() }
            try await Server(
                on: .messages(requests, write: { message in reply.yield(message) }), onDrop: { failure in Issue.record(failure) },
                { (request: AutomationRequest) in
                    switch request {
                    case .subscribe: return .stream(batches: batches.async)
                    default:
                        Issue.record("Expected a subscription, received \(request)")
                        return .value(nil)
                    }
                }
            ).run()
        }()
        defer { request.finish() }
        let recorded = try RecordedMessages.recorded.get()
        let events = recorded.notifications("changed")
        let ordered = try [#require(events.last), #require(events.first), #require(recorded.notifications("observed").first)]
        let sessions = try read(
            JSONValue.self,
            #"""
            [
              {"onConsole":true,"locked":false,"asleep":false,"secureInput":{"frontmostWhenEnabled":4242}},
              {"onConsole":false,"locked":true,"asleep":false}
            ]
            """#)
        let subscribe = #"{"jsonrpc":"2.0","id":"sub-1","method":"subscribe"}"#
        let acknowledge = #"{"jsonrpc":"2.0","method":"@effect/rpc/Ack","params":{"requestId":"sub-1"}}"#
        let decoder = JSONDecoder()
        var frames = replies.makeAsyncIterator()
        request.yield(Data(subscribe.utf8))
        try await [sessions, .array(ordered)].async.forEach { result in
            let chunk = try await frames.requireNext()
            expectNoDifference(try decoder.decode(JSONValue.self, from: chunk), .object(["jsonrpc": .string("2.0"), "id": .string("sub-1"), "chunk": .bool(true), "result": result]))
            request.yield(Data(acknowledge.utf8))
        }
        let completion = try await frames.requireNext()
        expectNoDifference(try decoder.decode(JSONValue.self, from: completion), .object(["jsonrpc": .string("2.0"), "id": .string("sub-1"), "result": .null]))
        request.finish()
        try await serving
        #expect(await frames.next(isolation: #isolation) == nil)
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
        expectNoDifference(try JSONValue(encoding: wrapped), .array(recorded))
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
