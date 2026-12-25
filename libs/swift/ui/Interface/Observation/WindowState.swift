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

    @MainActor public init(window: NSWindow, application: NSApplication = .shared) {
        let resolvedScreen = window.screen ?? NSScreen.main
        self.windowNumber = window.windowNumber
        self.frame = window.frame
        self.contentLayoutRect = window.contentLayoutRect
        self.screenFrame = resolvedScreen?.frame ?? .zero
        self.screenVisibleFrame = resolvedScreen?.visibleFrame ?? .zero
        self.backingScaleFactor = window.backingScaleFactor
        self.isKey = window.isKeyWindow
        self.isMain = window.isMainWindow
        self.isVisible = window.isVisible
        self.isMiniaturized = window.isMiniaturized
        self.isFullScreen = window.styleMask.contains(.fullScreen)
        self.isLiveResizing = window.inLiveResize
        self.isOccluded = !window.isVisible || !window.occlusionState.contains(.visible)
        self.isActiveApplication = application.isActive
        self.screenHeadroom = resolvedScreen?.maximumExtendedDynamicRangeColorComponentValue ?? 1
    }

    public var visibility: WindowVisibility { WindowVisibility(self) }

    public var chromeHeight: CGFloat { max(0, frame.height - contentLayoutRect.height) }

    public var availableScreenHeight: CGFloat { max(0, screenVisibleFrame.height - chromeHeight) }
}

@MemberwiseInit(.public) public struct WindowVisibility: Equatable, Hashable, Sendable {
    public static let detached = Self(windowNumber: 0, isVisible: false, isOccluded: true, isMiniaturized: false)

    public var windowNumber: Int = 0
    public var isVisible: Bool = false
    public var isOccluded: Bool = true
    public var isMiniaturized: Bool = false

    public init(_ state: WindowState) { self.init(windowNumber: state.windowNumber, isVisible: state.isVisible, isOccluded: state.isOccluded, isMiniaturized: state.isMiniaturized) }

    public var isEffectivelyVisible: Bool { isVisible && !isOccluded && !isMiniaturized }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var windowObserver: WindowObserver? }
