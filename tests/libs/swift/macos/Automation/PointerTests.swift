internal import CasePathsCore
internal import Clocks
internal import CoreGraphics
internal import CustomDump
internal import Encoding
internal import Foundation
internal import Keyboard
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import Automation
@testable internal import WindowServer

// --- [FIXTURES] ------------------------------------------------------------------------

private let dragCases: [(record: WindowRecord, draggingFrame: CGRect?)] = [
    (
        record: WindowRecord(id: 41, ownerPID: 501, bounds: CGRect(x: 100, y: 200, width: 64, height: 48), level: DesktopCursor.draggingWindowLevel, alpha: 1),
        draggingFrame: CGRect(x: 100, y: 200, width: 64, height: 48)
    ), (record: WindowRecord(id: 41, ownerPID: 501, bounds: CGRect(x: 0, y: 0, width: 1512, height: 982), level: CGWindowLevelForKey(.screenSaverWindow), alpha: 1), draggingFrame: nil),
    (record: WindowRecord(id: 41, ownerPID: 501, bounds: CGRect(x: 10, y: 30, width: 800, height: 600), level: CGWindowLevelForKey(.normalWindow), alpha: 1), draggingFrame: nil),
    (record: WindowRecord(id: 41, ownerPID: 501, bounds: CGRect(x: 100, y: 200, width: 64, height: 48), level: DesktopCursor.draggingWindowLevel, alpha: 0), draggingFrame: nil)
]
private let frame = CGRect(x: 100, y: 200, width: 800, height: 600)
private let toolbar = CGRect(x: 100, y: 228, width: 800, height: 40)
private let margin: CGFloat = 4
private let panel = CGRect(x: 460, y: 198, width: 880, height: 448)
private let closeButton = CGRect(x: 480, y: 218, width: 14, height: 16)
private let surfaces: [(surface: ActionStep.PressSurface, starts: Bool)] = [
    (ActionStep.PressSurface(point: CGPoint(x: 500, y: 227), window: frame, titled: 28, parts: [], bars: [], resizable: false, responsive: false), true),
    (ActionStep.PressSurface(point: CGPoint(x: 500, y: 228), window: frame, titled: 28, parts: [], bars: [], resizable: false, responsive: false), false),
    (ActionStep.PressSurface(point: CGPoint(x: 500, y: 228), window: frame, titled: 28, parts: [], bars: [toolbar], resizable: false, responsive: false), true),
    (ActionStep.PressSurface(point: CGPoint(x: 500, y: 268), window: frame, titled: 28, parts: [], bars: [toolbar], resizable: false, responsive: false), false),
    (ActionStep.PressSurface(point: CGPoint(x: 500, y: 210), window: frame, titled: 28, parts: [], bars: [toolbar], resizable: false, responsive: true), false),
    (ActionStep.PressSurface(point: CGPoint(x: 500, y: 240), window: frame, titled: 28, parts: [], bars: [toolbar], resizable: false, responsive: true), false),
    (ActionStep.PressSurface(point: CGPoint(x: 103, y: 500), window: frame, titled: 28, parts: [], bars: [], resizable: true, responsive: true), true),
    (ActionStep.PressSurface(point: CGPoint(x: 104, y: 500), window: frame, titled: 28, parts: [], bars: [], resizable: true, responsive: true), false),
    (ActionStep.PressSurface(point: CGPoint(x: 896, y: 500), window: frame, titled: 28, parts: [], bars: [], resizable: true, responsive: false), true),
    (ActionStep.PressSurface(point: CGPoint(x: 895, y: 500), window: frame, titled: 28, parts: [], bars: [], resizable: true, responsive: false), false),
    (ActionStep.PressSurface(point: CGPoint(x: 103, y: 500), window: frame, titled: 28, parts: [], bars: [], resizable: false, responsive: false), false),
    (ActionStep.PressSurface(point: CGPoint(x: 500, y: 200), window: frame, titled: 0, parts: [], bars: [], resizable: false, responsive: false), false),
    (ActionStep.PressSurface(point: CGPoint(x: 900, y: 210), window: panel, titled: 28, parts: [closeButton], bars: [], resizable: true, responsive: false), true),
    (ActionStep.PressSurface(point: CGPoint(x: 900, y: 253), window: panel, titled: 28, parts: [closeButton], bars: [], resizable: true, responsive: false), true),
    (ActionStep.PressSurface(point: CGPoint(x: 900, y: 254), window: panel, titled: 28, parts: [closeButton], bars: [], resizable: true, responsive: false), false)
]

// --- [TESTS] ---------------------------------------------------------------------------

struct PointerTests {
    @Test(arguments: [false, true]) func observesHoverWhenPixelsAreRequested(_ pixels: Bool) {
        let readBack = ActionStep.ReadBack(contact: .hover, edges: ActionStep.everyEdge, observing: pixels ? [.pixels] : [])
        #expect(readBack.is(\.pixels) == pixels)
        #expect(readBack.is(\.posting) == !pixels)
    }

    @Test(arguments: dragCases) func statesADragOnlyWhileShowingVisibleWindowAtDraggingLevel(record: WindowRecord, draggingFrame: CGRect?) async {
        let location = CGPoint(x: 120, y: 210)
        let controller = CursorController { frame in DesktopCursor(location: location, draggingFrame: frame) }
        let desktopCursor = await controller.currentCursor(windows: [record])
        let tree = InterfaceTree(sequence: 0, containers: [], located: [:], pointer: .init(cursor: desktopCursor?.shape, draggingFrame: desktopCursor?.draggingFrame))
        expectNoDifference(tree.pointer?.draggingFrame, draggingFrame)
    }

    @Test func projectsSystemAndCustomCursorShapesIntoPointerWireFormat() throws {
        let systemTree = InterfaceTree(sequence: 0, containers: [], located: [:], pointer: .init(cursor: .system(name: "pointingHand"), draggingFrame: nil))
        expectNoDifference(systemTree.pointer?.cursor, .system(name: "pointingHand"))

        let customTree = InterfaceTree(
            sequence: 0, containers: [], located: [:],
            pointer: .init(cursor: .custom(digest: "abcd1234", hotSpot: CGPoint(x: 4, y: 6), size: CGSize(width: 24, height: 24)), draggingFrame: CGRect(x: 10, y: 20, width: 40, height: 40)))
        let fields = try JSONDecoder().decode([String: JSONValue].self, from: JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]).encode(customTree))
        switch fields["pointer"] {
        case .object(let pointer):
            switch pointer["cursor"] {
            case .object(let cursor):
                expectNoDifference(cursor["_tag"], .string("custom"))
                expectNoDifference(cursor["digest"], .string("abcd1234"))
            default: Issue.record("Expected encoded cursor object")
            }
        default: Issue.record("Expected encoded pointer object")
        }
    }

    @Test(arguments: [
        (frame: CGRect?.some(.zero), activation: CGPoint?.some(CGPoint(x: 0, y: 1117)), aimed: SIMD2<Double>?.none), (frame: nil, activation: CGPoint(x: 0, y: 1117), aimed: nil),
        (frame: CGRect(x: 100, y: 200, width: 60, height: 20), activation: CGPoint(x: 0, y: 1117), aimed: SIMD2(130, 210)),
        (frame: CGRect(x: 100, y: 200, width: 60, height: 20), activation: CGPoint(x: 110, y: 205), aimed: SIMD2(110, 205))
    ]) func aimsAtAPointInsideTheElementFrameOrNowhere(frame: CGRect?, activation: CGPoint?, aimed: SIMD2<Double>?) {
        expectNoDifference(ActionStep.Sample.aimed(within: frame, at: activation)?.at, aimed)
    }

    @Test(arguments: surfaces) func startsAWindowSessionOnlyOnUnansweredChromeOrAResizeEdge(surface: ActionStep.PressSurface, starts: Bool) {
        expectNoDifference(surface.startsWindowSession(within: margin), starts)
    }

    @Test(arguments: [
        (at: SIMD2<Double>(300, 300), down: CGMouseButton?.none, refusal: AutomationError(.outsideWindow)),
        (at: SIMD2<Double>(120, 210), down: CGMouseButton?.some(.right), refusal: AutomationError(.hardwareButtonHeld))
    ]) func refusesAPressBeforeSendingAnything(at point: SIMD2<Double>, down: CGMouseButton?, refusal: AutomationError) async throws {
        let posted = Mutex<[CGEventType]>([])
        let window = WindowRecord(id: 41, ownerPID: 501, bounds: CGRect(x: 100, y: 200, width: 64, height: 48))
        let connection = try ServerConnection(
            transport: ServerTransport(
                postEvent: { event, _ in posted.withLock { held in held.append(event.type) } }, hardwareButtonHeld: { button in button == down },
                windows: { _, ids, _ in [window].filter { record in ids.contains(record.id) } }))
        let refused = await Result { () async throws(AutomationError) in
            let click = Input(
                contact: .button(.left), path: [ActionStep.Sample(at: point)], hold: .zero, modifiers: [], schedule: Input.Schedule(count: 1, every: nil, jitter: .zero),
                edges: Set(ActionStep.Edge.allCases))
            var generator = SystemRandomNumberGenerator()
            let source: CGEventSource =
                switch CGEventSource(stateID: .privateState) {
                case let source?: source
                case nil: throw AutomationError(.refused)
                }
            let events = try click.timeline(
                doubleClick: .milliseconds(500), keyRepeat: nil, frame: { _ in .milliseconds(8) }, layout: { _, _ in nil }, clickState: 1, using: &generator, source: source)
            return try await InputRoute.window(number: 41).post(
                Input.Timeline(source: source, events: events, partials: []), for: 501, connection: connection, clock: ImmediateClock(), matching: { _ in }
            ).posted
        }
        expectNoDifference(refused[case: \.failure]?.reason, refusal.reason)
        expectNoDifference(posted.withLock(\.self), [])
    }

    @Test func authenticatesPointerAndRemoteOwnerEventsAgainstWindowOwnerConnection() async throws {
        let owner = ProcessInfo.processInfo.processIdentifier
        let authenticated = Mutex<[(type: CGEventType, pid: pid_t, version: UInt32)]>([])
        let posted = Mutex<[(type: CGEventType, pid: pid_t, window: Int64)]>([])
        let window: WindowRecord = {
            var record = WindowRecord(id: 41, ownerPID: owner, bounds: CGRect(x: 100, y: 200, width: 64, height: 48))
            record.ownerConnection = 77
            return record
        }()
        let windowField = try #require(CGEventField.windowNumber)
        let connection = try ServerConnection(
            transport: ServerTransport(
                connectionIdentity: { cid in cid == 77 ? (owner, 99) : nil },
                authenticateEvent: { event, pid, version in
                    authenticated.withLock { held in held.append((event.type, pid, version)) }
                    return true
                }, postEvent: { event, pid in posted.withLock { held in held.append((event.type, pid, event.getIntegerValueField(windowField))) } },
                windows: { _, ids, _ in [window].filter { record in ids.isEmpty || ids.contains(record.id) } }))
        var generator = SystemRandomNumberGenerator()
        let clickSource = try #require(CGEventSource(stateID: .privateState))
        let click = Input(
            contact: .button(.left), path: [ActionStep.Sample(at: SIMD2(120, 220))], hold: .zero, modifiers: [], schedule: Input.Schedule(count: 1, every: nil, jitter: .zero),
            edges: Set(ActionStep.Edge.allCases))
        let clickEvents = try click.timeline(
            doubleClick: .milliseconds(500), keyRepeat: nil, frame: { _ in .milliseconds(8) }, layout: { _, _ in nil }, clickState: 1, using: &generator, source: clickSource)
        let clickResult = try await InputRoute.window(number: 41).post(
            Input.Timeline(source: clickSource, events: clickEvents, partials: []), for: owner &+ 1, connection: connection, clock: ImmediateClock(), matching: { _ in })
        expectNoDifference(clickResult.posted, 3)
        expectNoDifference(authenticated.withLock { held in held.map(\.pid) }, [owner, owner, owner])
        expectNoDifference(authenticated.withLock { held in held.map(\.version) }, [99, 99, 99])
        expectNoDifference(posted.withLock { held in held.map(\.type) }, [.mouseMoved, .leftMouseDown, .leftMouseUp])
        expectNoDifference(posted.withLock { held in held.map(\.window) }, [41, 41, 41])

        authenticated.withLock { held in held.removeAll() }
        posted.withLock { held in held.removeAll() }
        let keySource = try #require(CGEventSource(stateID: .privateState))
        let key = Input(contact: .key(.code(0)), path: [], hold: .zero, modifiers: [], schedule: Input.Schedule(count: 1, every: nil, jitter: .zero), edges: Set(ActionStep.Edge.allCases))
        let keyEvents = try key.timeline(
            doubleClick: .milliseconds(500), keyRepeat: nil, frame: { _ in .milliseconds(8) }, layout: { _, _ in nil }, clickState: 1, using: &generator, source: keySource)
        let keyResult = try await InputRoute.window(number: 41).post(
            Input.Timeline(source: keySource, events: keyEvents, partials: []), for: owner &+ 1, connection: connection, clock: ImmediateClock(), matching: { _ in })
        expectNoDifference(keyResult.posted, 2)
        expectNoDifference(authenticated.withLock { held in held.map(\.pid) }, [owner, owner])
        expectNoDifference(authenticated.withLock { held in held.map(\.version) }, [99, 99])
        expectNoDifference(posted.withLock { held in held.map(\.pid) }, [owner, owner])
        expectNoDifference(posted.withLock { held in held.map(\.window) }, [41, 41])
    }
}
