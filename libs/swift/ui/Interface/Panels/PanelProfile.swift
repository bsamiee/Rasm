public import AppKit
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct PanelProfile: Equatable, Sendable {
    private static let stationary: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .stationary, .ignoresCycle]

    public static let popover = Self()
    public static let menuBar = Self(allowsPinning: true)

    public static let launcher = Self(
        level: .floating, collectionPolicy: [.moveToActiveSpace, .canJoinAllApplications, .fullScreenAuxiliary, .transient], activatesApplication: true, allowsMainWindow: true, usesFirstMouse: false,
        allowsInactiveToolTips: false, prefersMouseMovedEvents: false)

    public static let barExtension = Self(chrome: .init(glassStyle: .clear, cornerPolicy: .themed(.panel), isInteractive: nil), dismissal: .init(dismissOnResignKey: false))

    public static let hud = Self(
        level: .statusBar, collectionPolicy: stationary, keyFocus: .never, usesFirstMouse: false, ignoresMouseEvents: true, allowsInactiveToolTips: false, prefersMouseMovedEvents: false,
        chrome: .init(glassStyle: .clear, cornerPolicy: .capsule(maximumRadius: nil)), dismissal: .manual)

    public static let tooltip = Self(keyFocus: .never, usesFirstMouse: false, ignoresMouseEvents: true, prefersMouseMovedEvents: false, chrome: .init(cornerPolicy: .themed(.card)), dismissal: .manual)
    public static let notch = Self(collectionPolicy: stationary, keyFocus: .whenNeeded, constrainToVisibleFrame: false, chrome: .init(glassStyle: nil, hasShadow: false))

    public var level: NSWindow.Level = .popUpMenu
    public var collectionPolicy: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .transient, .ignoresCycle]
    public var isNonactivating: Bool = true
    public var activatesApplication: Bool = false
    public var keyFocus: KeyFocus = .whenShown
    public var installsEditMenu: Bool = true
    public var allowsMainWindow: Bool = false
    public var usesFirstMouse: Bool = true
    public var ignoresMouseEvents: Bool = false
    public var takesClicksOnCardsAlone: Bool = false
    public var hidesOnDeactivate: Bool = false
    public var worksWhenModal: Bool = false
    public var staysAboveLockScreen: Bool = false
    public var allowsInactiveToolTips: Bool = true
    public var constrainToVisibleFrame: Bool = true
    public var prefersMouseMovedEvents: Bool = true
    public var chrome: PanelChromeConfiguration = .init()
    public var motionPolicy: Motion.Policy = .system
    public var transition: SurfaceTransitionConfiguration?
    public var renderThrottleHz: Int?
    public var dismissal: PanelDismissalPolicy = .init()
    public var allowsPinning: Bool = false
    public var sizing: PanelSizing = .fitted
    public var notchPresentation: NotchPresentation = .expanded

    public var pinned: Self {
        var profile = self
        profile.level = NSWindow.Level(min(level.rawValue, NSWindow.Level.floating.rawValue))
        profile.collectionPolicy = collectionPolicy.subtracting([.transient, .stationary]).union(.managed)
        profile.hidesOnDeactivate = false
        profile.dismissal.dismissOnResignKey = false
        profile.dismissal.dismissOnOutsideClick = false
        return profile
    }

    public var styleMask: NSWindow.StyleMask { isNonactivating ? [.borderless, .nonactivatingPanel] : [.borderless] }

    public static func hudOverlay(level: NSWindow.Level = .floating, glassStyle: NSGlassEffectView.Style? = nil, cornerPolicy: CornerRadii.Style? = nil, interactive: Bool = false) -> Self {
        Self(
            level: level, collectionPolicy: stationary, keyFocus: .never, usesFirstMouse: interactive, ignoresMouseEvents: !interactive, allowsInactiveToolTips: false, constrainToVisibleFrame: false,
            prefersMouseMovedEvents: interactive, chrome: PanelChromeConfiguration(glassStyle: glassStyle, cornerPolicy: cornerPolicy ?? .fixed(0), hasShadow: false), dismissal: .manual)
    }
}

@MemberwiseInit(.public) public struct PanelChromeConfiguration: Equatable, Sendable {
    public var glassStyle: NSGlassEffectView.Style? = .regular
    public var cornerPolicy: CornerRadii.Style = .themed(.sheet)
    public var cornerRadii: SurfaceCornerRadii? = nil
    public var isInteractive: Bool? = false
    public var hasShadow: Bool = true
    public var tint: SwiftUI.Color? = nil

    var layer: KeyPath<SurfaceStyle, SurfaceStyle.Layer> { glassStyle == .clear ? \.clearPanel : \.panel }

    var cornersDependOnSize: Bool {
        switch (cornerPolicy, cornerRadii) {
        case (.capsule, .some): true
        case (.capsule, nil), (.themed, _), (.concentric, _), (.concentricMinimum, _), (.fixed, _): false
        }
    }

    func resolved(in theme: Theme) -> Self {
        Self(
            glassStyle: glassStyle, cornerPolicy: cornerPolicy.resolved(in: theme), cornerRadii: cornerRadii, isInteractive: isInteractive ?? theme.surface.isInteractive, hasShadow: hasShadow,
            tint: tint)
    }

    func usesNativeGlass(in theme: Theme, reduceTransparency: Bool) -> Bool {
        let layer = theme.surface[keyPath: layer]
        return glassStyle != nil && theme.surface.usesGlass(reduceTransparency: reduceTransparency) && layer.backdrop == nil && layer.glass == SurfaceStyle()[keyPath: self.layer].glass
    }

    func outline(in direction: LayoutDirection) -> ConcentricRectangle {
        let uniform = cornerPolicy.edgeCornerStyle
        func style(_ radius: CGFloat?) -> Edge.Corner.Style { radius.map { .fixed(max(0, $0)) } ?? uniform }
        return switch cornerRadii?.logical(in: direction) {
        case let radii?:
            ConcentricRectangle(
                topLeadingCorner: style(radii.topLeading), topTrailingCorner: style(radii.topTrailing), bottomLeadingCorner: style(radii.bottomLeading),
                bottomTrailingCorner: style(radii.bottomTrailing))
        case nil: ConcentricRectangle(corners: uniform, isUniform: true)
        }
    }

    func resolvedCornerRadii(in theme: Theme, direction: LayoutDirection, size: CGSize = .zero) -> RectangleCornerRadii {
        let uniform: CGFloat =
            switch cornerPolicy.resolved(in: theme) {
            case .fixed(let radius), .concentricMinimum(let radius): radius
            case .themed(let tier): theme.radii[tier]
            case .concentric: theme.radii.sheet
            case .capsule(let maximum): min(maximum ?? .infinity, size.width * 0.5, size.height * 0.5)
            }
        return (cornerRadii ?? SurfaceCornerRadii()).resolved(in: direction, otherwise: uniform)
    }

    func cornerConfiguration(in size: CGSize) -> NSViewCornerConfiguration {
        let uniform: NSViewCornerRadius =
            switch cornerPolicy {
            case .themed, .concentric: .containerConcentric
            case .concentricMinimum(let minimum): .containerConcentric(max(0, minimum))
            case .fixed(let radius): .fixed(max(0, radius))
            case .capsule(let maximum): .fixed(max(0, min(maximum ?? .infinity, size.width * 0.5, size.height * 0.5)))
            }
        func corner(_ radius: CGFloat?) -> NSViewCornerRadius { radius.map { .fixed(max(0, $0)) } ?? uniform }
        return switch (cornerPolicy, cornerRadii) {
        case (.capsule(let maximum), nil): maximum.map { .capsule(maximumRadius: max(0, $0)) } ?? .capsule
        case (_, nil): .uniformCorners(radius: uniform)
        case (_, let radii?):
            .corners(topLeftRadius: corner(radii.topLeft), topRightRadius: corner(radii.topRight), bottomLeftRadius: corner(radii.bottomLeft), bottomRightRadius: corner(radii.bottomRight))
        }
    }
}

@MemberwiseInit(.public) public struct SurfaceCornerRadii: Equatable, Sendable {
    public var topLeft: CGFloat? = nil
    public var topRight: CGFloat? = nil
    public var bottomLeft: CGFloat? = nil
    public var bottomRight: CGFloat? = nil

    func logical(in direction: LayoutDirection) -> (topLeading: CGFloat?, topTrailing: CGFloat?, bottomLeading: CGFloat?, bottomTrailing: CGFloat?) {
        direction == .leftToRight ? (topLeft, topRight, bottomLeft, bottomRight) : (topRight, topLeft, bottomRight, bottomLeft)
    }

    func resolved(in direction: LayoutDirection, otherwise fallback: CGFloat = 0) -> RectangleCornerRadii {
        let (topLeading, topTrailing, bottomLeading, bottomTrailing) = logical(in: direction)
        func radius(_ stated: CGFloat?) -> CGFloat { max(0, stated ?? fallback) }
        return RectangleCornerRadii(topLeading: radius(topLeading), bottomLeading: radius(bottomLeading), bottomTrailing: radius(bottomTrailing), topTrailing: radius(topTrailing))
    }
}

@MemberwiseInit(.public) public struct PanelDismissalPolicy: Equatable, Sendable {
    public static let manual = Self(dismissOnResignKey: false, dismissOnOutsideClick: false, dismissOnEscape: false)

    public var dismissOnResignKey: Bool = true
    public var dismissOnOutsideClick: Bool = true
    public var dismissOnEscape: Bool = true
    public var consumesUnhandledEscape: Bool = false
}

public enum KeyFocus: Hashable, Sendable {
    case never
    case whenNeeded
    case whenShown
}

@MemberwiseInit(.public) public struct PanelSizing: Equatable, Sendable {
    public static let fitted = Self()
    public static let tallest = Self(keepsTallestHeight: true)

    public var keepsTallestHeight: Bool = false
    public var allowedReversals: Int = 4
    public var reversalInterval: Duration = .seconds(1)
}

@MemberwiseInit(.public) public struct NotchPresentation: Equatable, Sendable {
    public static let expanded = Self(staysOpen: true)
    public static let onClick = Self()
    public static func onHover(_ dwell: HoverDwell = .asymmetric) -> Self { Self(dwell: dwell) }

    public var staysOpen: Bool = false
    public var dwell: HoverDwell? = nil
    public var hoverSlop: CGFloat = 12
    public var pressDelay: Duration = .milliseconds(400)
    public var swipeDistance: CGFloat? = 30
}
