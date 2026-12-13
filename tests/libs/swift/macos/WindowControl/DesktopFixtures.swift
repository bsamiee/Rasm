internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import Tagged
internal import WindowServer

@testable internal import WindowControl

// --- [FIXTURES] ------------------------------------------------------------------------

enum DesktopFixtures {
    static let primaryUUID = UUID(uuidString: "11111111-1111-1111-1111-111111111111") ?? UUID()
    static let secondaryUUID = UUID(uuidString: "22222222-2222-2222-2222-222222222222") ?? UUID()

    static let primaryDisplay = DisplayFrame(
        id: 1, bounds: CGRect(x: 0, y: 0, width: 1_920, height: 1_080), uuid: primaryUUID, usableBounds: CGRect(x: 0, y: 40, width: 1_920, height: 1_040), diagonalInches: 27, scale: 2, isMain: true)

    static let secondaryDisplay = DisplayFrame(
        id: 2, bounds: CGRect(x: 1_920, y: 0, width: 1_440, height: 900), uuid: secondaryUUID, usableBounds: CGRect(x: 1_920, y: 40, width: 1_440, height: 860), diagonalInches: 24, scale: 2,
        isMain: false)

    static func makeWindow(
        id: WindowSnapshot.ID, pid: pid_t = 100, bundleID: String = "com.example.Editor", appName: String = "Editor", title: String = "Document",
        frame: CGRect = CGRect(x: 100, y: 100, width: 800, height: 600), displayID: DisplayFrame.ID = 1, spaceID: Tagged<Space, UInt64> = 10, isSticky: Bool = false, opacity: Float = 1,
        mruRank: Int = 1
    ) -> WindowSnapshot {
        WindowSnapshot(
            id: id, pid: pid, bundleID: bundleID, appName: appName, title: title, frame: frame, displayID: displayID, spaceID: spaceID, isSticky: isSticky, opacity: opacity, mruRank: mruRank)
    }

    static func makeState(windows: [WindowSnapshot] = [], focusedWindowID: WindowSnapshot.ID? = nil, policy: DesktopPolicy = .standard) -> DesktopState {
        DesktopState(
            displays: [primaryDisplay, secondaryDisplay], activeDisplayID: primaryDisplay.id, activeSpaceByDisplay: [primaryUUID: 10, secondaryUUID: 20],
            windows: Dictionary(uniqueKeysWithValues: windows.map { window in (window.id, window) }), focusedWindowID: focusedWindowID ?? windows.first?.id, settings: WindowSettings(policy: policy))
    }
}
