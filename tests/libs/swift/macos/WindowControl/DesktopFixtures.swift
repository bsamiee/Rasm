internal import CasePathsCore
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import Keyboard
internal import Pointer
internal import Processes
internal import Tagged
internal import Trackpad
internal import WindowServer

@testable internal import WindowControl

// --- [FIXTURES] ------------------------------------------------------------------------

enum DesktopFixtures {
    static let primaryUUID = UUID(uuidString: "11111111-1111-1111-1111-111111111111") ?? UUID()
    static let secondaryUUID = UUID(uuidString: "22222222-2222-2222-2222-222222222222") ?? UUID()

    static let primaryDisplay = Display(
        configuration: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 1_920, height: 1_080), uuid: primaryUUID, scale: 2, diagonalInches: 27, isMain: true),
        usableBounds: CGRect(x: 0, y: 40, width: 1_920, height: 1_040))

    static let secondaryDisplay = Display(
        configuration: .init(id: 2, bounds: CGRect(x: 1_920, y: 0, width: 1_440, height: 900), uuid: secondaryUUID, scale: 2, diagonalInches: 24, isMain: false),
        usableBounds: CGRect(x: 1_920, y: 40, width: 1_440, height: 860))

    static let displays = [primaryDisplay, secondaryDisplay]
    static let surface = ZoneSurfaceKey(displayUUID: primaryUUID, spaceID: 10)

    private static func instanceID(for id: WindowSnapshot.ID) -> UUID {
        let value = id.rawValue
        return UUID(uuid: (0x57, 0x49, 0x4E, 0x44, 0, 0, 0x40, 0, 0x80, 0, 0, 0, UInt8((value >> 24) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)))
    }

    static func makeWindow(
        id: WindowSnapshot.ID, pid: pid_t = 100, bundleID: String = "com.example.Editor", appName: String = "Editor", title: String = "Document",
        frame: CGRect = CGRect(x: 100, y: 100, width: 800, height: 600), displayID: Display.ID = 1, spaceID: Tagged<Space, UInt64> = 10, isSticky: Bool = false, opacity: Float = 1, mruRank: Int = 1,
        ownerConnection: Int32? = 8
    ) -> WindowSnapshot {
        WindowSnapshot(
            id: id, instance: instanceID(for: id), pid: pid, bundleID: bundleID, appName: appName, title: title, frame: frame, displayID: displayID, spaceID: spaceID, cornerRadii: .uniform(16),
            isSticky: isSticky, opacity: opacity, mruRank: mruRank, process: ProcessInstance(pid: pid, started: 100), ownerConnection: ownerConnection)
    }

    static func swipe(
        _ transition: TouchRecognizer.Transition, _ action: GestureBinding.Action = .stripViewport(fallback: nil), over target: WindowSnapshot? = nil, at x: CGFloat = 0.5, time: Duration = .zero,
        session id: UUID = primaryUUID
    ) -> DesktopEvent {
        let origin = TrackpadGestureEvent.Origin(location: .zero, modifiers: [], target: target, display: primaryDisplay, surface: surface, region: .anywhere)
        let session = TrackpadGestureEvent.Session(id: id, registrationID: secondaryUUID, decision: .binding(.swipe(direction: .left, fingerCount: 3), action, origin))
        return .input(
            .trackpadGesture(
                TrackpadGestureEvent(deviceID: 1, kind: .swipe(direction: .left, fingerCount: 3), transition: transition, session: session, centroid: CGPoint(x: x, y: 0.5), timestamp: time)))
    }

    static func zoned(_ windows: [WindowSnapshot] = [], columns: Int = 2, policy: DesktopPolicy = .standard) -> DesktopState {
        var state = makeState(windows: windows, policy: policy)
        state.run(.zones(.assign(layout: ZoneLayout(name: "Columns", kind: .columns(count: columns), spacing: 0, quickHotkey: 3), surface: surface)))
        return state
    }

    static func makeState(windows: [WindowSnapshot] = [], focusedWindowID: WindowSnapshot.ID? = nil, policy: DesktopPolicy = .standard) -> DesktopState {
        DesktopState(
            displays: displays, activeDisplayID: primaryDisplay.id, activeSpaceByDisplay: [primaryUUID: 10, secondaryUUID: 20],
            windows: Dictionary(uniqueKeysWithValues: windows.map { window in (window.id, window) }), focusedWindowID: focusedWindowID ?? windows.first?.id, settings: WindowSettings(policy: policy))
    }
}

extension DesktopState {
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
    var toasts: [String] { compactMap { effect in effect[case: \.flashToast]?.title } }
}

extension WindowSnapshot {
    func record(at bounds: CGRect? = nil, tags: WindowTags = [], spaces: [SpaceRecord.ID]? = nil) -> WindowRecord {
        WindowRecord(id: id.rawValue, ownerPID: pid, bounds: bounds ?? frame, ownerConnection: ownerConnection ?? 0, title: title, isOrderedIn: true, tags: tags, spaceIDs: spaces ?? [spaceID])
    }

    func hover(at cursor: CGPoint, phase: GesturePhase, kind: DragKind = .move, isModifierDrag: Bool = false, zonePreview: ZonePreview? = nil, dropTarget: DragDropTarget? = nil) -> DesktopEvent {
        let grip = DragGrip(window: record(), origin: cursor, kind: kind, isModifierDrag: isModifierDrag)
        return .input(.dragHover(DragHoverEvent(grip: grip, cursor: cursor, phase: phase, zonePreview: zonePreview, dropTarget: dropTarget)))
    }
}

extension WindowController.Operations {
    static var obliging: Self {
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
