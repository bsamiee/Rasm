internal import CasePathsCore
internal import Clocks
internal import CoreGraphics
internal import CustomDump
internal import Encoding
internal import Fixtures
internal import Foundation
internal import Keyboard
internal import Synchronization
internal import Testing

@testable internal import Automation
@testable internal import WindowServer

// --- [FIXTURES] ------------------------------------------------------------------------

private enum Delivery: Equatable {
    case stamped(CGEventType, for: pid_t, version: UInt32)
    case posted(CGEventType, to: pid_t, window: Int64)
}

private func timeline(_ contact: InputContact, along path: [SIMD2<Double>]) throws -> sending InputTimeline {
    let source = try #require(CGEventSource(stateID: .privateState))
    let input = Input(contact, along: path.map { ActionStep.Sample(at: $0) })
    var generator = SeededGenerator(seed: 1)
    let events = try input.timeline(doubleClick: .milliseconds(500), keyRepeat: nil, frame: { _ in .milliseconds(8) }, layout: { _, _ in nil }, clickState: 1, using: &generator, source: source)
    return InputTimeline(source: source, events: events, partials: [], dwellAfterLastEvent: .zero)
}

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

    // --- [OBSERVATION]

    @Test(arguments: [false, true]) func observesHoverWhenPixelsAreRequested(_ pixels: Bool) {
        let readBack = ActionStep.ReadBack(of: Input<ActionStep.Sample>(.hover), observing: pixels ? [.pixels] : [])
        #expect((readBack.pixels != nil) == pixels)
        #expect((readBack.posting != nil) == !pixels)
    }

    @Test(arguments: dragCases) func statesADragOnlyWhileShowingVisibleWindowAtDraggingLevel(record: WindowRecord, draggingFrame: CGRect?) {
        expectNoDifference(DesktopCursor.draggedFrame(in: [record]), draggingFrame)
    }

    // --- [CURSORS]

    @Test func writesACustomCursorBesideItsTag() throws {
        let customTree = InterfaceTree(
            sequence: 0, containers: [], located: [:],
            pointer: .init(cursor: .custom(digest: "abcd1234", hotSpot: CGPoint(x: 4, y: 6), size: CGSize(width: 24, height: 24)), draggingFrame: CGRect(x: 10, y: 20, width: 40, height: 40)))
        let cursor = try #require(try JSONValue(encoding: customTree)["pointer"]?["cursor"])
        expectNoDifference(cursor["_tag"], .string("custom"))
        expectNoDifference(cursor["digest"], .string("abcd1234"))
    }

    // --- [WINDOW_DRAGS]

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
        (at: SIMD2<Double>(300, 300), down: CGMouseButton?.none, refusal: AutomationError.outsideWindow),
        (at: SIMD2<Double>(120, 210), down: CGMouseButton?.some(.right), refusal: AutomationError.hardwareButtonHeld)
    ]) func refusesAPressBeforeSendingAnything(at point: SIMD2<Double>, down: CGMouseButton?, refusal: AutomationError) async throws {
        let window = WindowRecord(id: 41, ownerPID: 501, bounds: CGRect(x: 100, y: 200, width: 64, height: 48))
        try await confirmation(expectedCount: 0) { posted in
            let connection = try ServerConnection(
                transport: ServerTransport(
                    postEvent: { _, _ in posted() }, hardwareButtonHeld: { button in button == down }, windows: { _, selection, _, _ in [window].filter { selection == .ids([$0.id]) } }))
            defer { await connection.finish() }
            await #expect(throws: refusal) {
                try await InputRoute.window(number: window.id).post(timeline(.button(.left), along: [point]), for: window.ownerPID, connection: connection, clock: ImmediateClock(), matching: { _ in })
            }
        }
    }

    // --- [INPUT_DELIVERY]

    @Test(arguments: [(.button(.left), [SIMD2(120, 220)], [.mouseMoved, .leftMouseDown, .leftMouseUp]), (.key(.code(0)), [], [.keyDown, .keyUp])] as [(InputContact, [SIMD2<Double>], [CGEventType])])
    func eachEventGoesToTheProcessThatOwnsTheWindowOnceStampedAsItsOwn(contact: InputContact, path: [SIMD2<Double>], types: [CGEventType]) async throws {
        let owner = ProcessInfo.processInfo.processIdentifier
        let deliveries = Mutex<[Delivery]>([])
        let window = WindowRecord(id: 41, ownerPID: owner, bounds: CGRect(x: 100, y: 200, width: 64, height: 48), ownerConnection: 77)
        let connections: [Int32: (process: pid_t, version: UInt32)] = [window.ownerConnection: (owner, 99)]
        let windowField = try #require(CGEventField.windowNumber)
        let connection = try ServerConnection(
            transport: ServerTransport(
                connectionIdentity: { connections[$0] },
                authenticateEvent: { event, pid, version in
                    deliveries.withLock { held in held.append(.stamped(event.type, for: pid, version: version)) }
                    return true
                }, postEvent: { event, pid in deliveries.withLock { held in held.append(.posted(event.type, to: pid, window: event.getIntegerValueField(windowField))) } },
                windows: { _, selection, _, _ in [window].filter { selection == .ids([$0.id]) } }))
        defer { await connection.finish() }
        let result = try await InputRoute.window(number: window.id).post(timeline(contact, along: path), for: owner &+ 1, connection: connection, clock: ImmediateClock(), matching: { _ in })
        expectNoDifference(result.posted, types.count)
        expectNoDifference(deliveries.withLock(\.self), types.flatMap { type in [.stamped(type, for: owner, version: 99), .posted(type, to: owner, window: Int64(window.id))] })
    }
}
