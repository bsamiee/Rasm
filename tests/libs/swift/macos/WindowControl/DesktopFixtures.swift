internal import CasePathsCore
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import Keyboard
internal import MacOSSPI
internal import Pointer
internal import Processes
internal import Tagged
internal import WindowServer

@testable internal import Trackpad
@testable internal import WindowControl

// --- [FIXTURES] ------------------------------------------------------------------------

let primaryDisplay = Display(
    configuration: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 1_920, height: 1_080), uuid: UUID(uuidString: "11111111-1111-1111-1111-111111111111"), scale: 2, diagonalInches: 27, isMain: true),
    usableBounds: CGRect(x: 0, y: 40, width: 1_920, height: 1_040))

let secondaryDisplay = Display(
    configuration: .init(id: 2, bounds: CGRect(x: 1_920, y: 0, width: 1_440, height: 900), uuid: UUID(uuidString: "22222222-2222-2222-2222-222222222222"), scale: 2, diagonalInches: 24),
    usableBounds: CGRect(x: 1_920, y: 40, width: 1_440, height: 860))

let connectedDisplays = [primaryDisplay, secondaryDisplay]
let primarySurface = ZoneSurfaceKey(displayUUID: primaryDisplay.uuid, spaceID: 10)
let secondarySurface = ZoneSurfaceKey(displayUUID: secondaryDisplay.uuid, spaceID: 20)

let usableScreen = primaryDisplay.usableBounds
let (leftHalf, rightHalf) = usableScreen.divided(atDistance: usableScreen.width / 2, from: .minXEdge)
let (topHalf, bottomHalf) = usableScreen.divided(atDistance: usableScreen.height / 2, from: .minYEdge)
let (topLeft, bottomLeft) = leftHalf.divided(atDistance: leftHalf.height / 2, from: .minYEdge)
let (topRight, bottomRight) = rightHalf.divided(atDistance: rightHalf.height / 2, from: .minYEdge)
let standing = CGRect(x: 200, y: 180, width: 700, height: 500)
let quarters = [topLeft, topRight, bottomLeft, bottomRight].enumerated().map { index, frame in WindowSnapshot(.init(rawValue: CGWindowID(index + 1)), frame: frame) }

extension DesktopEvent {
    static func swipe(
        _ transition: TouchRecognizer.Transition, _ action: GestureBinding.Action = .stripViewport(fallback: nil), over target: WindowSnapshot? = nil, at x: CGFloat = 0.5, time: Duration = .zero,
        session id: UUID = primaryDisplay.uuid
    ) -> DesktopEvent {
        let origin = TrackpadGestureEvent.Origin(location: .zero, modifiers: [], target: target, display: primaryDisplay, surface: primarySurface, region: .anywhere)
        let session = TrackpadGestureEvent.Session(id: id, registrationID: secondaryDisplay.uuid, decision: .binding(GestureBinding(.left, fingerCount: 3), action, origin))
        return .input(.trackpadGesture(TrackpadGestureEvent(transition, in: session, at: x, time: time)))
    }
}

extension TrackpadGestureEvent {
    init(_ transition: TouchRecognizer.Transition, in session: Session, at x: CGFloat = 0.5, time: Duration = .zero, receivedAt: Duration = .zero) {
        let recognized = TouchRecognizer.Event(
            deviceID: 1, number: 0, startedAt: .zero, timestamp: time, fingerCount: 3, gesture: .swipe, transition: transition, centroid: CGPoint(x: x, y: 0.5), translation: CGVector(dx: -0.1, dy: 0),
            axis: .horizontal, scale: 1, rotation: nil, velocity: nil)
        self.init(recognized: recognized, session: session, receivedAt: receivedAt)
    }
}

extension DesktopState {
    init(_ windows: [WindowSnapshot], focusedWindowID: WindowSnapshot.ID? = nil, policy: DesktopPolicy = .standard) {
        self.init(
            displays: connectedDisplays, activeDisplayID: primaryDisplay.id,
            activeSpaceByDisplay: [primarySurface.displayUUID: primarySurface.spaceID, secondarySurface.displayUUID: secondarySurface.spaceID],
            windows: Dictionary(uniqueKeysWithValues: windows.map { window in (window.id, window) }), focusedWindowID: focusedWindowID ?? windows.first?.id, settings: WindowSettings(policy: policy))
    }

    static func zoned(_ windows: [WindowSnapshot] = [], columns: Int = 2) -> Self {
        var state = Self(windows)
        state.run(.zones(.assign(layout: ZoneLayout(name: "Columns", kind: .columns(count: columns), quickHotkey: 3), surface: primarySurface)))
        return state
    }

    var shown: [WindowSnapshot.ID: CGRect] { Dictionary(uniqueKeysWithValues: projectedWindows().map { window in (window.id, window.frame) }) }

    @discardableResult mutating func run(_ command: WindowCommand, on target: WindowTarget = .focused) -> [DesktopEffect] { reduce(.execute(command: command, target: target)) }

    mutating func perform(_ event: DesktopEvent) {
        let previous = self
        reduce(event).flatMap(\.writes).forEach { write in _ = settle(write, with: .applied(write.targetFrame), from: previous) }
    }
}

extension DesktopEffect { var writes: [FrameWriteRequest] { self[case: \.writeFrames] ?? [] } }

extension [DesktopEffect] {
    var written: [WindowSnapshot.ID: CGRect] { Dictionary(flatMap(\.writes).map { request in (WindowSnapshot.ID(rawValue: request.windowID), request.targetFrame) }) { _, last in last } }
    var focused: [WindowSnapshot.ID] { compactMap { effect in effect[case: \.focusWindow]?.window.id } }
    var notices: [String] { compactMap { effect in effect[case: \.showNotice]?.title } }
}

extension WindowSnapshot {
    init(
        _ id: ID, pid: pid_t = 100, bundleID: String = "com.example.Editor", appName: String = "Editor", title: String = "Document", frame: CGRect = CGRect(x: 100, y: 100, width: 800, height: 600),
        displayID: Display.ID = primaryDisplay.id, spaceID: Tagged<Space, UInt64> = primarySurface.spaceID, isSticky: Bool = false, opacity: Float = 1, mruRank: Int = 1, ownerConnection: Int32? = 8
    ) {
        let value = id.rawValue.bigEndian
        let bytes = RawSpan(bytesOf: value)
        let instance = UUID(uuid: (0x57, 0x49, 0x4E, 0x44, 0, 0, 0x40, 0, 0x80, 0, 0, 0, bytes[0], bytes[1], bytes[2], bytes[3]))
        self.init(
            id: id, instance: instance, pid: pid, bundleID: bundleID, appName: appName, title: title, frame: frame, displayID: displayID, spaceID: spaceID, cornerRadii: .uniform(16),
            isSticky: isSticky, opacity: opacity, mruRank: mruRank, process: ProcessInstance(pid: pid, started: 100), ownerConnection: ownerConnection)
    }

    func record(at bounds: CGRect? = nil, tags: WindowTags = [], spaces: [SpaceRecord.ID]? = nil) -> WindowRecord {
        WindowRecord(id: id.rawValue, ownerPID: pid, bounds: bounds ?? frame, ownerConnection: ownerConnection ?? 0, title: title, isOrderedIn: true, tags: tags, spaceIDs: spaces ?? [spaceID])
    }

    func hover(at cursor: CGPoint, phase: GesturePhase, kind: DragKind = .move, isModifierDrag: Bool = false, zonePreview: ZonePreview? = nil, dropTarget: DragDropTarget? = nil) -> DesktopEvent {
        let source = DragSource(window: record(), origin: cursor, kind: kind, isModifierDrag: isModifierDrag)
        return .input(.dragHover(DragHoverEvent(source: source, cursor: cursor, phase: phase, zonePreview: zonePreview, dropTarget: dropTarget)))
    }
}

extension WindowController.Operations {
    static var accepting: Self {
        Self(
            write: { requests, _, _, _ in (FrameWriteReport(outcomes: Dictionary(uniqueKeysWithValues: requests.map { request in (request.windowID, .applied(request.targetFrame)) })), []) },
            launch: { _, _ in ProcessInstance(pid: 900, started: 100) }, perform: { _, _, _ in }, isCurrent: { _ in true }, read: { window, _ in window.record() })
    }
}

extension DecodingError {
    var field: String? {
        switch self {
        case .keyNotFound(let key, _): key.stringValue
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context): context.codingPath.last?.stringValue
        @unknown default: nil
        }
    }
}
