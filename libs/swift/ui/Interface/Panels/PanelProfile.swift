public import AppKit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum PanelArchetype: String, Hashable, CaseIterable, Sendable {
    case popover
    case launcher
    case barExtension
    case hud
    case tooltip
    case notch
}

public enum NotchPresentation: Equatable, Sendable {
    case expanded
    case onHover
}

// --- [MODELS] --------------------------------------------------------------------------

public enum SurfaceCornerPolicy: Equatable, Sendable {
    case themed(SurfaceRadiusTier)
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

    public init(topLeft: CGFloat? = nil, topRight: CGFloat? = nil, bottomLeft: CGFloat? = nil, bottomRight: CGFloat? = nil) {
        self.topLeft = topLeft
        self.topRight = topRight
        self.bottomLeft = bottomLeft
        self.bottomRight = bottomRight
    }
}

public struct PanelChromeConfiguration: Equatable, Sendable {
    public var glassStyle: NSGlassEffectView.Style?
    public var cornerPolicy: SurfaceCornerPolicy
    public var cornerRadii: SurfaceCornerRadii?
    public var interaction: SurfaceInteractivity
    public var hasShadow: Bool
    public var tint: SwiftUI.Color?

    public init(
        glassStyle: NSGlassEffectView.Style? = .regular, cornerPolicy: SurfaceCornerPolicy = .themed(.sheet), cornerRadii: SurfaceCornerRadii? = nil, interaction: SurfaceInteractivity = .passive,
        hasShadow: Bool = true, tint: SwiftUI.Color? = nil
    ) {
        self.glassStyle = glassStyle
        self.cornerPolicy = cornerPolicy
        self.cornerRadii = cornerRadii
        self.interaction = interaction
        self.hasShadow = hasShadow
        self.tint = tint
    }

    func resolved(in theme: Theme) -> Self {
        let corners: SurfaceCornerPolicy =
            switch cornerPolicy {
            case .themed(let tier): theme.surface.usesConcentricCorners ? .concentricMinimum(theme.radii.value(for: tier)) : .fixed(theme.radii.value(for: tier))
            default: cornerPolicy
            }
        return Self(
            glassStyle: glassStyle, cornerPolicy: corners, cornerRadii: cornerRadii, interaction: interaction.isInteractive(in: theme.surface, isEnabled: true) ? .interactive : .passive,
            hasShadow: hasShadow, tint: tint)
    }

    var role: SurfaceConfiguration.GlassRole { glassStyle == .clear ? .clearPanel : .panel }

    func usesNativeGlass(in theme: Theme, reduceTransparency: Bool) -> Bool { glassStyle != nil && theme.surface.usesGlass(reduceTransparency: reduceTransparency) && theme.surface.glass[role] == nil }

    func outline(in direction: LayoutDirection) -> ConcentricRectangle {
        let uniform: Edge.Corner.Style =
            switch cornerPolicy {
            case .themed(let tier): .fixed(Theme.default.radii.value(for: tier))
            case .concentric: .concentric
            case .concentricMinimum(let minimum): .concentric(minimum: .fixed(max(0, minimum)))
            case .fixed(let radius): .fixed(max(0, radius))
            case .capsule(let maximum): .fixed(max(0, maximum ?? .infinity))
            }
        let leadingIsLeft = direction == .leftToRight
        func style(_ radius: CGFloat?) -> Edge.Corner.Style { radius.map { .fixed(max(0, $0)) } ?? uniform }
        return switch cornerRadii {
        case let radii?:
            ConcentricRectangle(
                topLeadingCorner: style(leadingIsLeft ? radii.topLeft : radii.topRight), topTrailingCorner: style(leadingIsLeft ? radii.topRight : radii.topLeft),
                bottomLeadingCorner: style(leadingIsLeft ? radii.bottomLeft : radii.bottomRight), bottomTrailingCorner: style(leadingIsLeft ? radii.bottomRight : radii.bottomLeft))
        case nil: ConcentricRectangle(corners: uniform)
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

public struct PanelProfile: Equatable, Sendable {
    public static let popover = Self(archetype: .popover)
    public static let launcher = Self(
        archetype: .launcher, level: .floating, collectionPolicy: [.moveToActiveSpace, .fullScreenAuxiliary, .transient], activatesApplication: true, allowsMainWindow: true, usesFirstMouse: false,
        allowsInactiveToolTips: false, prefersMouseMovedEvents: false)
    public static let barExtension = Self(
        archetype: .barExtension, chrome: .init(glassStyle: .clear, cornerPolicy: .themed(.panel), interaction: .automatic), dismissal: .init(dismissOnResignKey: false))
    public static let hud = Self(
        archetype: .hud, level: .statusBar, collectionPolicy: [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle], allowsKeyWindow: false, usesFirstMouse: false,
        ignoresMouseEvents: true, allowsInactiveToolTips: false, prefersMouseMovedEvents: false, chrome: .init(glassStyle: .clear, cornerPolicy: .capsule(maximumRadius: nil)), dismissal: .manual)
    public static let tooltip = Self(
        archetype: .tooltip, allowsKeyWindow: false, usesFirstMouse: false, ignoresMouseEvents: true, prefersMouseMovedEvents: false, chrome: .init(cornerPolicy: .themed(.card)), dismissal: .manual)
    public static let notch = Self(
        archetype: .notch, collectionPolicy: [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle], takesKeyOnPresentation: false, constrainToVisibleFrame: false,
        chrome: .init(glassStyle: nil, hasShadow: false))

    public let archetype: PanelArchetype
    public var level: NSWindow.Level = .popUpMenu
    public var collectionPolicy: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
    public var isNonactivating = true
    public var activatesApplication = false
    public var allowsKeyWindow = true
    public var takesKeyOnPresentation = true
    public var allowsMainWindow = false
    public var usesFirstMouse = true
    public var ignoresMouseEvents = false
    public var hidesOnDeactivate = false
    public var allowsInactiveToolTips = true
    public var constrainToVisibleFrame = true
    public var prefersMouseMovedEvents = true
    public var chrome = PanelChromeConfiguration()
    public var dismissal = PanelDismissalPolicy()
    public var notchPresentation: NotchPresentation = .expanded
}
