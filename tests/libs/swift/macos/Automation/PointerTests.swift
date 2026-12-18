internal import AppKit
internal import AsyncAlgorithms
internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Encoding
internal import Foundation
internal import Keyboard
internal import QuartzCore
internal import Testing
internal import os

@testable internal import Automation
@testable internal import WindowServer

// --- [CONSTANTS] -----------------------------------------------------------------------

private let dragCases: [(record: WindowRecord, draggingFrame: CGRect?)] = [
    (
        record: WindowRecord(id: 41, ownerPID: 501, bounds: CGRect(x: 100, y: 200, width: 64, height: 48), level: DesktopCursor.draggingWindowLevel, alpha: 1),
        draggingFrame: CGRect(x: 100, y: 200, width: 64, height: 48)
    ), (record: WindowRecord(id: 41, ownerPID: 501, bounds: CGRect(x: 0, y: 0, width: 1512, height: 982), level: CGWindowLevelForKey(.screenSaverWindow), alpha: 1), draggingFrame: nil),
    (record: WindowRecord(id: 41, ownerPID: 501, bounds: CGRect(x: 10, y: 30, width: 800, height: 600), level: CGWindowLevelForKey(.normalWindow), alpha: 1), draggingFrame: nil),
    (record: WindowRecord(id: 41, ownerPID: 501, bounds: CGRect(x: 100, y: 200, width: 64, height: 48), level: DesktopCursor.draggingWindowLevel, alpha: 0), draggingFrame: nil)
]

// --- [OPERATIONS] ----------------------------------------------------------------------

struct PointerTests {
    @Test(arguments: dragCases) func statesADragOnlyWhileShowingVisibleWindowAtDraggingLevel(record: WindowRecord, draggingFrame: CGRect?) async {
        let location = CGPoint(x: 120, y: 210)
        let controller = CursorController(cursorLocation: { location }, current: { frame in DesktopCursor(location: location, draggingFrame: frame) }, warp: { _ in })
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

    @MainActor @Test func leavesThePointerWhereItIsForEveryStepPostedToAWindowBehindOthers() async throws {
        let application = NSApplication.shared
        _ = application.setActivationPolicy(.accessory)
        application.finishLaunching()
        let visible = try #require(NSScreen.main).visibleFrame
        let window = NSWindow(contentRect: NSRect(x: visible.midX - 120, y: visible.midY - 80, width: 240, height: 160), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        CATransaction.flush()
        defer { window.close() }
        let connection = try ServerConnection()
        let number = CGWindowID(window.windowNumber)
        let top = try #require(NSScreen.screens.first).frame.maxY
        let center = SIMD2<Double>(Double(window.frame.midX), Double(top - window.frame.midY))
        let pointer = { @Sendable () -> CGPoint in CGEvent(source: nil)?.location ?? .zero }
        let tap = Set(ActionStep.Edge.allCases)
        let once = Input.Schedule(count: 1, every: nil, jitter: .zero)
        let steps: [(route: InputRoute, input: Input)] = [
            (.window(number: number), Input(contact: .button(.left), path: [.init(at: center)], hold: .zero, modifiers: [], schedule: once, edges: tap)),
            (.window(number: number), Input(contact: .button(.left), path: [.init(at: center)], hold: .zero, modifiers: [], schedule: Input.Schedule(count: 2, every: nil, jitter: .zero), edges: tap)),
            (.window(number: number), Input(contact: .button(.right), path: [.init(at: center)], hold: .zero, modifiers: [], schedule: once, edges: tap)),
            (.window(number: number), Input(contact: .button(.left), path: [.init(at: center - 40), .init(at: center + 40)], hold: .milliseconds(120), modifiers: [], schedule: once, edges: tap)),
            (.window(number: number), Input(contact: .wheel(by: SIMD2(0, -60), unit: .pixel), path: [.init(at: center)], hold: .zero, modifiers: [], schedule: once, edges: tap)),
            (.window(number: number), Input(contact: .hover, path: [.init(at: center - 30), .init(at: center + 30)], hold: .milliseconds(60), modifiers: [], schedule: once, edges: tap)),
            (.process(receiver: nil), Input(contact: .key(.special(.escape)), path: [], hold: .zero, modifiers: [], schedule: once, edges: tap))
        ]
        let environment = ActionStep.InputEnvironment(policy: ActionPolicy(), clock: ContinuousClock())
        let process = getpid()
        let readings = try await Array(
            steps.async.map { @MainActor step in
                let before = pointer()
                let timeline = try await environment.timeline(for: [step.input], clickState: 1, using: nil)
                let posted = try await step.route.post(timeline, for: process, connection: connection, clock: ContinuousClock(), matching: { _ in }).posted
                return (posted: posted, moved: pointer() != before)
            })
        #expect(readings.allSatisfy { reading in reading.posted > 0 })
        expectNoDifference(readings.map(\.moved), Array(repeating: false, count: steps.count))
    }

    @MainActor @Test func refusesAPointOutsideItsWindowBeforeSendingAnything() async throws {
        let application = NSApplication.shared
        _ = application.setActivationPolicy(.accessory)
        let visible = try #require(NSScreen.main).visibleFrame
        let window = NSWindow(contentRect: NSRect(x: visible.midX - 60, y: visible.midY - 40, width: 120, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        CATransaction.flush()
        defer { window.close() }
        let connection = try ServerConnection()
        let number = CGWindowID(window.windowNumber)
        let top = try #require(NSScreen.screens.first).frame.maxY
        let environment = ActionStep.InputEnvironment(policy: ActionPolicy(), clock: ContinuousClock())
        let outside = Input(
            contact: .button(.left), path: [.init(at: SIMD2<Double>(Double(window.frame.maxX) + 50, Double(top - window.frame.midY)))], hold: .zero, modifiers: [],
            schedule: Input.Schedule(count: 1, every: nil, jitter: .zero), edges: Set(ActionStep.Edge.allCases))
        let refusal = await Result { () async throws(AutomationError) in
            try await InputRoute.window(number: number).post(
                try await environment.timeline(for: [outside], clickState: 1, using: nil), for: getpid(), connection: connection, clock: ContinuousClock(), matching: { _ in }
            ).posted
        }
        expectNoDifference(refusal[case: \.failure]?.reason, .outsideWindow)
    }
}
