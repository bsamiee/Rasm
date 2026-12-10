public import AppKit

// --- [TYPES] ---------------------------------------------------------------------------

public enum PanelArchetype: String, Hashable, CaseIterable, Sendable {
    private enum CornerRadius {
        static let launcher: CGFloat = 20
        static let barExtension: CGFloat = 16
        static let tooltip: CGFloat = 10
        static let notch: CGFloat = 24
    }

    case popover
    case launcher
    case barExtension
    case hud
    case tooltip
    case notch

    public var profile: PanelProfile {
        switch self {
            case .popover:
                PanelProfile(
                    archetype: self,
                    level: .popUpMenu,
                    collectionPolicy: [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle],
                    isNonactivating: true,
                    activatesApplication: false,
                    allowsKeyWindow: true,
                    allowsMainWindow: false,
                    usesFirstMouse: true,
                    ignoresMouseEvents: false,
                    hidesOnDeactivate: false,
                    allowsInactiveToolTips: true,
                    constrainToVisibleFrame: true,
                    prefersMouseMovedEvents: true,
                    chrome: PanelChromeConfiguration(
                        glassStyle: .regular,
                        cornerPolicy: .concentric,
                        isInteractiveGlass: false,
                        hasShadow: true,
                        tintOpacity: 0,
                    ),
                    dismissal: PanelDismissalPolicy(
                        dismissOnResignKey: true,
                        dismissOnOutsideClick: true,
                        dismissOnEscape: true,
                    ),
                )
            case .launcher:
                PanelProfile(
                    archetype: self,
                    level: .floating,
                    collectionPolicy: [.moveToActiveSpace, .fullScreenAuxiliary, .transient],
                    isNonactivating: true,
                    activatesApplication: true,
                    allowsKeyWindow: true,
                    allowsMainWindow: true,
                    usesFirstMouse: false,
                    ignoresMouseEvents: false,
                    hidesOnDeactivate: false,
                    allowsInactiveToolTips: false,
                    constrainToVisibleFrame: true,
                    prefersMouseMovedEvents: false,
                    chrome: PanelChromeConfiguration(
                        glassStyle: .regular,
                        cornerPolicy: .fixed(CornerRadius.launcher),
                        isInteractiveGlass: false,
                        hasShadow: true,
                        tintOpacity: 0,
                    ),
                    dismissal: PanelDismissalPolicy(
                        dismissOnResignKey: true,
                        dismissOnOutsideClick: true,
                        dismissOnEscape: true,
                    ),
                )
            case .barExtension:
                PanelProfile(
                    archetype: self,
                    level: .popUpMenu,
                    collectionPolicy: [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle],
                    isNonactivating: true,
                    activatesApplication: false,
                    allowsKeyWindow: true,
                    allowsMainWindow: false,
                    usesFirstMouse: true,
                    ignoresMouseEvents: false,
                    hidesOnDeactivate: false,
                    allowsInactiveToolTips: true,
                    constrainToVisibleFrame: true,
                    prefersMouseMovedEvents: true,
                    chrome: PanelChromeConfiguration(
                        glassStyle: .clear,
                        cornerPolicy: .fixed(CornerRadius.barExtension),
                        isInteractiveGlass: true,
                        hasShadow: true,
                        tintOpacity: 0,
                    ),
                    dismissal: PanelDismissalPolicy(
                        dismissOnResignKey: false,
                        dismissOnOutsideClick: true,
                        dismissOnEscape: true,
                    ),
                )
            case .hud:
                PanelProfile(
                    archetype: self,
                    level: .statusBar,
                    collectionPolicy: [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle],
                    isNonactivating: true,
                    activatesApplication: false,
                    allowsKeyWindow: false,
                    allowsMainWindow: false,
                    usesFirstMouse: false,
                    ignoresMouseEvents: true,
                    hidesOnDeactivate: false,
                    allowsInactiveToolTips: false,
                    constrainToVisibleFrame: true,
                    prefersMouseMovedEvents: false,
                    chrome: PanelChromeConfiguration(
                        glassStyle: .clear,
                        cornerPolicy: .capsule(maximumRadius: nil),
                        isInteractiveGlass: false,
                        hasShadow: true,
                        tintOpacity: 0,
                    ),
                    dismissal: PanelDismissalPolicy(
                        dismissOnResignKey: false,
                        dismissOnOutsideClick: false,
                        dismissOnEscape: false,
                    ),
                )
            case .tooltip:
                PanelProfile(
                    archetype: self,
                    level: .popUpMenu,
                    collectionPolicy: [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle],
                    isNonactivating: true,
                    activatesApplication: false,
                    allowsKeyWindow: false,
                    allowsMainWindow: false,
                    usesFirstMouse: false,
                    ignoresMouseEvents: true,
                    hidesOnDeactivate: false,
                    allowsInactiveToolTips: true,
                    constrainToVisibleFrame: true,
                    prefersMouseMovedEvents: false,
                    chrome: PanelChromeConfiguration(
                        glassStyle: .regular,
                        cornerPolicy: .fixed(CornerRadius.tooltip),
                        isInteractiveGlass: false,
                        hasShadow: true,
                        tintOpacity: 0,
                    ),
                    dismissal: PanelDismissalPolicy(
                        dismissOnResignKey: false,
                        dismissOnOutsideClick: false,
                        dismissOnEscape: false,
                    ),
                )
            case .notch:
                PanelProfile(
                    archetype: self,
                    level: .popUpMenu,
                    collectionPolicy: [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle],
                    isNonactivating: true,
                    activatesApplication: false,
                    allowsKeyWindow: true,
                    allowsMainWindow: false,
                    usesFirstMouse: true,
                    ignoresMouseEvents: false,
                    hidesOnDeactivate: false,
                    allowsInactiveToolTips: true,
                    constrainToVisibleFrame: false,
                    prefersMouseMovedEvents: true,
                    chrome: PanelChromeConfiguration(
                        glassStyle: nil,
                        cornerPolicy: .fixed(CornerRadius.notch),
                        isInteractiveGlass: false,
                        hasShadow: false,
                        tintOpacity: 0,
                    ),
                    dismissal: PanelDismissalPolicy(
                        dismissOnResignKey: true,
                        dismissOnOutsideClick: true,
                        dismissOnEscape: true,
                    ),
                )
        }
    }
}

public enum PanelWindowLevel: Hashable, Sendable {
    case floating
    case statusBar
    case mainMenu
    case popUpMenu
    case screenSaver
    case custom(Int)

    public var appKitLevel: NSWindow.Level {
        switch self {
            case .floating: .floating
            case .statusBar: .statusBar
            case .mainMenu: .mainMenu
            case .popUpMenu: .popUpMenu
            case .screenSaver: .screenSaver
            case .custom(let rawValue): NSWindow.Level(rawValue)
        }
    }
}

public struct PanelCollectionPolicy: OptionSet, Hashable, Sendable {
    public let rawValue: UInt

    public static let canJoinAllSpaces = Self(rawValue: 1 << 0)
    public static let moveToActiveSpace = Self(rawValue: 1 << 1)
    public static let fullScreenAuxiliary = Self(rawValue: 1 << 2)
    public static let transient = Self(rawValue: 1 << 3)
    public static let ignoresCycle = Self(rawValue: 1 << 4)
    public static let stationary = Self(rawValue: 1 << 5)

    private static let appKitMappings: [(Self, NSWindow.CollectionBehavior)] = [
        (.canJoinAllSpaces, .canJoinAllSpaces),
        (.moveToActiveSpace, .moveToActiveSpace),
        (.fullScreenAuxiliary, .fullScreenAuxiliary),
        (.transient, .transient),
        (.ignoresCycle, .ignoresCycle),
        (.stationary, .stationary),
    ]

    public init(rawValue: UInt) {
        self.rawValue = rawValue
    }

    public var appKitBehavior: NSWindow.CollectionBehavior {
        Self.appKitMappings.reduce(NSWindow.CollectionBehavior()) { behavior, entry in
            contains(entry.0) ? behavior.union(entry.1) : behavior
        }
    }
}

public enum SurfaceGlassStyle: Hashable, Sendable {
    case regular
    case clear
}

// --- [MODELS] --------------------------------------------------------------------------

public enum SurfaceCornerPolicy: Equatable, Sendable {
    case concentric
    case concentricMinimum(CGFloat)
    case fixed(CGFloat)
    case capsule(maximumRadius: CGFloat?)
}

public struct SurfaceCornerRadii: Equatable, Sendable {
    public let topLeft: CGFloat?
    public let topRight: CGFloat?
    public let bottomLeft: CGFloat?
    public let bottomRight: CGFloat?

    public init(
        topLeft: CGFloat? = nil,
        topRight: CGFloat? = nil,
        bottomLeft: CGFloat? = nil,
        bottomRight: CGFloat? = nil,
    ) {
        self.topLeft = topLeft
        self.topRight = topRight
        self.bottomLeft = bottomLeft
        self.bottomRight = bottomRight
    }
}

public struct PanelChromeConfiguration: Equatable, Sendable {
    public var glassStyle: SurfaceGlassStyle?
    public var cornerPolicy: SurfaceCornerPolicy
    public var isInteractiveGlass: Bool
    public var hasShadow: Bool
    public var tintOpacity: Double

    public init(
        glassStyle: SurfaceGlassStyle? = .regular,
        cornerPolicy: SurfaceCornerPolicy = .concentric,
        isInteractiveGlass: Bool = false,
        hasShadow: Bool = true,
        tintOpacity: Double = 0,
    ) {
        self.glassStyle = glassStyle
        self.cornerPolicy = cornerPolicy
        self.isInteractiveGlass = isInteractiveGlass
        self.hasShadow = hasShadow
        self.tintOpacity = tintOpacity
    }
}

public struct PanelDismissalPolicy: Equatable, Sendable {
    public var dismissOnResignKey: Bool
    public var dismissOnOutsideClick: Bool
    public var dismissOnEscape: Bool

    public init(
        dismissOnResignKey: Bool = true,
        dismissOnOutsideClick: Bool = true,
        dismissOnEscape: Bool = true,
    ) {
        self.dismissOnResignKey = dismissOnResignKey
        self.dismissOnOutsideClick = dismissOnOutsideClick
        self.dismissOnEscape = dismissOnEscape
    }
}

public struct PanelProfile: Equatable, Sendable {
    public var archetype: PanelArchetype
    public var level: PanelWindowLevel
    public var collectionPolicy: PanelCollectionPolicy
    public var isNonactivating: Bool
    public var activatesApplication: Bool
    public var allowsKeyWindow: Bool
    public var allowsMainWindow: Bool
    public var usesFirstMouse: Bool
    public var ignoresMouseEvents: Bool
    public var hidesOnDeactivate: Bool
    public var allowsInactiveToolTips: Bool
    public var constrainToVisibleFrame: Bool
    public var prefersMouseMovedEvents: Bool
    public var chrome: PanelChromeConfiguration
    public var dismissal: PanelDismissalPolicy

    public init(
        archetype: PanelArchetype,
        level: PanelWindowLevel,
        collectionPolicy: PanelCollectionPolicy,
        isNonactivating: Bool,
        activatesApplication: Bool,
        allowsKeyWindow: Bool,
        allowsMainWindow: Bool,
        usesFirstMouse: Bool,
        ignoresMouseEvents: Bool,
        hidesOnDeactivate: Bool,
        allowsInactiveToolTips: Bool,
        constrainToVisibleFrame: Bool,
        prefersMouseMovedEvents: Bool,
        chrome: PanelChromeConfiguration,
        dismissal: PanelDismissalPolicy,
    ) {
        self.archetype = archetype
        self.level = level
        self.collectionPolicy = collectionPolicy
        self.isNonactivating = isNonactivating
        self.activatesApplication = activatesApplication
        self.allowsKeyWindow = allowsKeyWindow
        self.allowsMainWindow = allowsMainWindow
        self.usesFirstMouse = usesFirstMouse
        self.ignoresMouseEvents = ignoresMouseEvents
        self.hidesOnDeactivate = hidesOnDeactivate
        self.allowsInactiveToolTips = allowsInactiveToolTips
        self.constrainToVisibleFrame = constrainToVisibleFrame
        self.prefersMouseMovedEvents = prefersMouseMovedEvents
        self.chrome = chrome
        self.dismissal = dismissal
    }
}
