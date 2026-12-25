public import AppKit
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum NotchPresentation: Equatable, Sendable {
    case expanded
    case onHover
}

public enum PanelSizing: Equatable, Sendable {
    case fitted
    case tallest
}

public struct SurfaceCornerRadii: Equatable, Sendable {
    public let topLeft: CGFloat?
    public let topRight: CGFloat?
    public let bottomLeft: CGFloat?
    public let bottomRight: CGFloat?

    public init(topLeft: CGFloat? = nil, topRight: CGFloat? = nil, bottomLeft: CGFloat? = nil, bottomRight: CGFloat? = nil) {
        self.topLeft = topLeft
        self.topRight = topRight
        self.bottomLeft = bottomLeft
        self.bottomRight = bottomRight
    }
}

public struct PanelChromeConfiguration: Equatable, Sendable {
    public var glassStyle: NSGlassEffectView.Style?
    public var cornerPolicy: CornerRadii.Style
    public var cornerRadii: SurfaceCornerRadii?
    public var isInteractive: Bool?
    public var hasShadow: Bool
    public var tint: SwiftUI.Color?

    public init(
        glassStyle: NSGlassEffectView.Style? = .regular, cornerPolicy: CornerRadii.Style = .themed(.sheet), cornerRadii: SurfaceCornerRadii? = nil, isInteractive: Bool? = false,
        hasShadow: Bool = true, tint: SwiftUI.Color? = nil
    ) {
        self.glassStyle = glassStyle
        self.cornerPolicy = cornerPolicy
        self.cornerRadii = cornerRadii
        self.isInteractive = isInteractive
        self.hasShadow = hasShadow
        self.tint = tint
    }

    var layer: KeyPath<SurfaceStyle, SurfaceStyle.Layer> { glassStyle == .clear ? \.clearPanel : \.panel }

    func resolved(in theme: Theme) -> Self {
        Self(
            glassStyle: glassStyle, cornerPolicy: cornerPolicy.resolved(in: theme), cornerRadii: cornerRadii, isInteractive: isInteractive ?? theme.surface.isInteractive, hasShadow: hasShadow,
            tint: tint)
    }

    func usesNativeGlass(in theme: Theme, reduceTransparency: Bool) -> Bool {
        glassStyle != nil && theme.surface.usesGlass(reduceTransparency: reduceTransparency) && theme.surface[keyPath: layer].glass == SurfaceStyle()[keyPath: layer].glass
    }

    func outline(in direction: LayoutDirection) -> ConcentricRectangle {
        let uniform = cornerPolicy.edgeCornerStyle
        let leadingIsLeft = direction == .leftToRight
        func style(_ radius: CGFloat?) -> Edge.Corner.Style { radius.map { .fixed(max(0, $0)) } ?? uniform }
        return switch cornerRadii {
        case let radii?:
            ConcentricRectangle(
                topLeadingCorner: style(leadingIsLeft ? radii.topLeft : radii.topRight), topTrailingCorner: style(leadingIsLeft ? radii.topRight : radii.topLeft),
                bottomLeadingCorner: style(leadingIsLeft ? radii.bottomLeft : radii.bottomRight), bottomTrailingCorner: style(leadingIsLeft ? radii.bottomRight : radii.bottomLeft))
        case nil: ConcentricRectangle(corners: uniform, isUniform: true)
        }
    }

    func resolvedCornerRadii(in theme: Theme, direction: LayoutDirection) -> RectangleCornerRadii {
        let fallback: CGFloat =
            switch cornerPolicy.resolved(in: theme) {
            case .fixed(let radius), .concentricMinimum(let radius): max(0, radius)
            case .themed(let tier): theme.radii[tier]
            case .concentric: theme.radii.sheet
            case .capsule(let maximum): max(0, maximum ?? theme.radii.pill)
            }
        let leadingIsLeft = direction == .leftToRight
        func resolve(_ radius: CGFloat?) -> CGFloat { radius.map { max(0, $0) } ?? fallback }
        return switch cornerRadii {
        case let radii?:
            RectangleCornerRadii(
                topLeading: resolve(leadingIsLeft ? radii.topLeft : radii.topRight), bottomLeading: resolve(leadingIsLeft ? radii.bottomLeft : radii.bottomRight),
                bottomTrailing: resolve(leadingIsLeft ? radii.bottomRight : radii.bottomLeft), topTrailing: resolve(leadingIsLeft ? radii.topRight : radii.topLeft))
        case nil: RectangleCornerRadii(topLeading: fallback, bottomLeading: fallback, bottomTrailing: fallback, topTrailing: fallback)
        }
    }
}

public struct PanelDismissalPolicy: Equatable, Sendable {
    public static let manual = Self(dismissOnResignKey: false, dismissOnOutsideClick: false, dismissOnEscape: false)

    public var dismissOnResignKey: Bool
    public var dismissOnOutsideClick: Bool
    public var dismissOnEscape: Bool

    public init(dismissOnResignKey: Bool = true, dismissOnOutsideClick: Bool = true, dismissOnEscape: Bool = true) {
        self.dismissOnResignKey = dismissOnResignKey
        self.dismissOnOutsideClick = dismissOnOutsideClick
        self.dismissOnEscape = dismissOnEscape
    }
}

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct PanelProfile: Equatable, Sendable {
    public static let popover = Self()
    public static let menuBar = Self(allowsPinning: true)
    public static let launcher = Self(
        level: .floating, collectionPolicy: [.moveToActiveSpace, .canJoinAllApplications, .fullScreenAuxiliary, .transient], activatesApplication: true, allowsMainWindow: true, usesFirstMouse: false,
        allowsInactiveToolTips: false, prefersMouseMovedEvents: false)
    public static let barExtension = Self(chrome: .init(glassStyle: .clear, cornerPolicy: .themed(.panel), isInteractive: nil), dismissal: .init(dismissOnResignKey: false))
    public static let hud = Self(
        level: .statusBar, collectionPolicy: [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .stationary, .ignoresCycle], allowsKeyWindow: false, usesFirstMouse: false,
        ignoresMouseEvents: true, allowsInactiveToolTips: false, prefersMouseMovedEvents: false, chrome: .init(glassStyle: .clear, cornerPolicy: .capsule(maximumRadius: nil)), dismissal: .manual)
    public static let tooltip = Self(
        allowsKeyWindow: false, usesFirstMouse: false, ignoresMouseEvents: true, prefersMouseMovedEvents: false, chrome: .init(cornerPolicy: .themed(.card)), dismissal: .manual)
    public static let notch = Self(
        collectionPolicy: [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .stationary, .ignoresCycle], takesKeyOnPresentation: false, constrainToVisibleFrame: false,
        chrome: .init(glassStyle: nil, hasShadow: false))

    public var level: NSWindow.Level = .popUpMenu
    public var collectionPolicy: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .transient, .ignoresCycle]
    public var isNonactivating: Bool = true
    public var activatesApplication: Bool = false
    public var allowsKeyWindow: Bool = true
    public var takesKeyOnPresentation: Bool = true
    public var allowsMainWindow: Bool = false
    public var usesFirstMouse: Bool = true
    public var ignoresMouseEvents: Bool = false
    public var hidesOnDeactivate: Bool = false
    public var staysAboveLockScreen: Bool = false
    public var allowsInactiveToolTips: Bool = true
    public var constrainToVisibleFrame: Bool = true
    public var prefersMouseMovedEvents: Bool = true
    public var chrome: PanelChromeConfiguration = .init()
    public var motionPolicy: Motion.Policy = .system
    public var renderThrottleHz: Int?
    public var dismissal: PanelDismissalPolicy = .init()
    public var allowsPinning: Bool = false
    public var sizing: PanelSizing = .fitted
    public var notchPresentation: NotchPresentation = .expanded

    public static func hudOverlay(level: NSWindow.Level = .floating, glassStyle: NSGlassEffectView.Style? = nil, cornerPolicy: CornerRadii.Style? = nil, interactive: Bool = false) -> Self {
        Self(
            level: level, collectionPolicy: [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .stationary, .ignoresCycle], allowsKeyWindow: false, takesKeyOnPresentation: false,
            usesFirstMouse: interactive, ignoresMouseEvents: !interactive, allowsInactiveToolTips: false, constrainToVisibleFrame: false, prefersMouseMovedEvents: interactive,
            chrome: PanelChromeConfiguration(glassStyle: glassStyle, cornerPolicy: cornerPolicy ?? .fixed(0), hasShadow: false), dismissal: .manual)
    }

    public var pinned: Self {
        var profile = self
        profile.level = NSWindow.Level(min(level.rawValue, NSWindow.Level.floating.rawValue))
        profile.collectionPolicy = collectionPolicy.subtracting([.transient, .stationary]).union(.managed)
        profile.hidesOnDeactivate = false
        profile.dismissal.dismissOnResignKey = false
        profile.dismissal.dismissOnOutsideClick = false
        return profile
    }

    var styleMask: NSWindow.StyleMask { isNonactivating ? [.borderless, .nonactivatingPanel] : [.borderless] }
}
