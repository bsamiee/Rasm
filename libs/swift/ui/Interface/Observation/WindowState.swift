public import AppKit
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct WindowState: Equatable, Sendable {
    public static let detached = Self()

    public var windowNumber: Int = 0
    public var frame: CGRect = .zero
    public var contentLayoutRect: CGRect = .zero
    public var screenFrame: CGRect = .zero
    public var screenVisibleFrame: CGRect = .zero
    public var backingScaleFactor: CGFloat = 1
    public var isKey: Bool = false
    public var isMain: Bool = false
    public var isVisible: Bool = false
    public var isMiniaturized: Bool = false
    public var isFullScreen: Bool = false
    public var isLiveResizing: Bool = false
    public var isOccluded: Bool = true
    public var isActiveApplication: Bool = false
    public var screenHeadroom: CGFloat = 1
    public var maximumFramesPerSecond: Int? = nil

    @MainActor public init(window: NSWindow, application: NSApplication = .shared) {
        let resolvedScreen = window.screen ?? NSScreen.main
        windowNumber = window.windowNumber
        frame = window.frame
        contentLayoutRect = window.contentLayoutRect
        screenFrame = resolvedScreen?.frame ?? .zero
        screenVisibleFrame = resolvedScreen?.visibleFrame ?? .zero
        backingScaleFactor = window.backingScaleFactor
        isKey = window.isKeyWindow
        isMain = window.isMainWindow
        isVisible = window.isVisible
        isMiniaturized = window.isMiniaturized
        isFullScreen = window.styleMask.contains(.fullScreen)
        isLiveResizing = window.inLiveResize
        isOccluded = !isVisible || !window.occlusionState.contains(.visible)
        isActiveApplication = application.isActive
        screenHeadroom = resolvedScreen?.maximumExtendedDynamicRangeColorComponentValue ?? 1
        maximumFramesPerSecond = resolvedScreen?.maximumFramesPerSecond
    }

    public var visibility: WindowVisibility { WindowVisibility(self) }
    public var chromeHeight: CGFloat { max(0, frame.height - contentLayoutRect.height) }
    public var availableScreenHeight: CGFloat { max(0, screenVisibleFrame.height - chromeHeight) }

    var isParked: Bool { !isVisible && !isMiniaturized }
}

@MemberwiseInit(.public) public struct WindowVisibility: Equatable, Hashable, Sendable {
    public static let detached = Self()

    public var windowNumber: Int = 0
    public var isVisible: Bool = false
    public var isOccluded: Bool = true
    public var isMiniaturized: Bool = false

    public init(_ state: WindowState) { self.init(windowNumber: state.windowNumber, isVisible: state.isVisible, isOccluded: state.isOccluded, isMiniaturized: state.isMiniaturized) }

    public var isEffectivelyVisible: Bool { isVisible && !isOccluded && !isMiniaturized }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSWindow { var isInteractiveForInput: Bool { isVisible && isOnActiveSpace && occlusionState.contains(.visible) && !isBlockedByModalInput } }

extension EnvironmentValues { @Entry public var windowObserver: WindowObserver? }
