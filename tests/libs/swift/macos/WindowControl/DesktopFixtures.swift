internal import CasePathsCore
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import Pointer
internal import Tagged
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

    static func makeWindow(
        id: WindowSnapshot.ID, pid: pid_t = 100, bundleID: String = "com.example.Editor", appName: String = "Editor", title: String = "Document",
        frame: CGRect = CGRect(x: 100, y: 100, width: 800, height: 600), displayID: Display.ID = 1, spaceID: Tagged<Space, UInt64> = 10, isSticky: Bool = false, opacity: Float = 1, mruRank: Int = 1
    ) -> WindowSnapshot {
        WindowSnapshot(
            id: id, pid: pid, bundleID: bundleID, appName: appName, title: title, frame: frame, displayID: displayID, spaceID: spaceID, cornerRadii: .uniform(16), isSticky: isSticky, opacity: opacity,
            mruRank: mruRank)
    }

    static func hover(
        _ id: WindowSnapshot.ID, at cursor: CGPoint, phase: GesturePhase, kind: DragKind = .move, isModifierDrag: Bool = false, multiZoneSpanningRequested: Bool = false,
        zonePreview: ZonePreview? = nil, dropTarget: DragDropTarget? = nil
    ) -> DragHoverEvent {
        let grip = DragGrip(window: WindowRecord(id: id.rawValue, ownerPID: 100, bounds: .zero), origin: cursor, kind: kind, isModifierDrag: isModifierDrag)
        return DragHoverEvent(grip: grip, cursor: cursor, phase: phase, multiZoneSpanningRequested: multiZoneSpanningRequested, zonePreview: zonePreview, dropTarget: dropTarget)
    }

    static func makeState(windows: [WindowSnapshot] = [], focusedWindowID: WindowSnapshot.ID? = nil, policy: DesktopPolicy = .standard) -> DesktopState {
        DesktopState(
            displays: displays, activeDisplayID: primaryDisplay.id, activeSpaceByDisplay: [primaryUUID: 10, secondaryUUID: 20],
            windows: Dictionary(uniqueKeysWithValues: windows.map { window in (window.id, window) }), focusedWindowID: focusedWindowID ?? windows.first?.id, settings: WindowSettings(policy: policy))
    }
}

extension [DesktopEffect] {
    var written: [WindowSnapshot.ID: CGRect] {
        Dictionary(flatMap { effect in effect[case: \.writeFrames] ?? [] }.map { request in (WindowSnapshot.ID(rawValue: request.windowID), request.targetFrame) }) { _, last in last }
    }
    var focused: [WindowSnapshot.ID] { compactMap { effect in effect[case: \.focusWindow]?.windowID } }
    var toasts: [String] { compactMap { effect in effect[case: \.flashToast]?.title } }
}
