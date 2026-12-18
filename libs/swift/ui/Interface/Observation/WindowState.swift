public import AppKit
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct WindowState: Equatable, Sendable {
    public let windowNumber: Int
    public let frame: CGRect
    public let contentLayoutRect: CGRect
    public let screenFrame: CGRect
    public let screenVisibleFrame: CGRect
    public let backingScaleFactor: CGFloat
    public let isKey: Bool
    public let isMain: Bool
    public let isVisible: Bool
    public let isMiniaturized: Bool
    public let isFullScreen: Bool
    public let isLiveResizing: Bool
    public let isOccluded: Bool
    public let isActiveApplication: Bool

    public static let detached = Self()

    public init(
        windowNumber: Int = 0, frame: CGRect = .zero, contentLayoutRect: CGRect = .zero, screenFrame: CGRect = .zero, screenVisibleFrame: CGRect = .zero, backingScaleFactor: CGFloat = 1,
        isKey: Bool = false, isMain: Bool = false, isVisible: Bool = false, isMiniaturized: Bool = false, isFullScreen: Bool = false, isLiveResizing: Bool = false, isOccluded: Bool = true,
        isActiveApplication: Bool = false
    ) {
        self.windowNumber = windowNumber
        self.frame = frame
        self.contentLayoutRect = contentLayoutRect
        self.screenFrame = screenFrame
        self.screenVisibleFrame = screenVisibleFrame
        self.backingScaleFactor = backingScaleFactor
        self.isKey = isKey
        self.isMain = isMain
        self.isVisible = isVisible
        self.isMiniaturized = isMiniaturized
        self.isFullScreen = isFullScreen
        self.isLiveResizing = isLiveResizing
        self.isOccluded = isOccluded
        self.isActiveApplication = isActiveApplication
    }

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
    }

    public var chromeHeight: CGFloat { max(0, frame.height - contentLayoutRect.height) }

    public var availableScreenHeight: CGFloat { max(0, screenVisibleFrame.height - chromeHeight) }
}

public struct WindowVisibility: Equatable, Hashable, Sendable {
    public let windowNumber: Int
    public let isVisible: Bool
    public let isOccluded: Bool
    public let isMiniaturized: Bool

    public static let detached = Self(windowNumber: 0, isVisible: false, isOccluded: true, isMiniaturized: false)

    public init(windowNumber: Int = 0, isVisible: Bool = false, isOccluded: Bool = true, isMiniaturized: Bool = false) {
        self.windowNumber = windowNumber
        self.isVisible = isVisible
        self.isOccluded = isOccluded
        self.isMiniaturized = isMiniaturized
    }

    public init(_ state: WindowState) {
        self.init(windowNumber: state.windowNumber, isVisible: state.isVisible, isOccluded: state.isOccluded, isMiniaturized: state.isMiniaturized)
    }

    public var isEffectivelyVisible: Bool { isVisible && !isOccluded && !isMiniaturized }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var windowState: WindowState = .detached
    @Entry public var windowObserver: WindowObserver?
}
