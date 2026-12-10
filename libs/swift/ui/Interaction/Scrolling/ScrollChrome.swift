public import AppKit
public import Appearance
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum ScrollerChrome: Equatable, Hashable, Sendable {
    case system
    case overlayNoSlot
    case hidden
}

public enum ScrollerEdge: Equatable, Hashable, Sendable {
    case automatic
    case opposite
}

public enum ScrollElasticity: Equatable, Hashable, Sendable {
    case automatic
    case clamped
}

public enum ScrollViewportSizing: Equatable, Hashable, Sendable {
    case unbounded
    case fitted(maxHeight: CGFloat? = nil)

    public var maxHeight: CGFloat? {
        switch self {
            case .unbounded: nil
            case .fitted(let maxHeight): maxHeight.flatMap { value in value.isFinite && value >= 0 ? value : nil }
        }
    }

    public var fitsContent: Bool {
        switch self {
            case .unbounded: false
            case .fitted: true
        }
    }
}

public enum ScrollEdgeFade: Equatable, Hashable, Sendable {
    case automatic
    case soft
    case hard

    public var swiftUIStyle: ScrollEdgeEffectStyle {
        switch self {
            case .automatic: .automatic
            case .soft: .soft
            case .hard: .hard
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct FloatingScrollAccessories: OptionSet, Hashable, Sendable {
    public static let leadingGutter = Self(rawValue: 1 << 0)
    public static let trailingMinimap = Self(rawValue: 1 << 1)
    public static let topHeader = Self(rawValue: 1 << 2)
    public static let bottomFooter = Self(rawValue: 1 << 3)

    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }
}

public struct ScrollerPalette: Equatable, Hashable, Sendable {
    public let knob: PerceptualColor
    public let knobHover: PerceptualColor
    public let track: PerceptualColor
    public let trackBorder: PerceptualColor

    public init(
        theme: Theme,
        colorScheme: ColorScheme,
        contrast: ColorSchemeContrast = .standard,
    ) {
        let resolved = theme.colors.resolved(for: colorScheme, contrast: contrast)
        let ground = resolved[.surface]
        let baseKnob = resolved[.muted].withContrast(against: [ground], requirement: contrast == .increased ? .text : .ui)
        let hoveredKnob = resolved[.secondary].withContrast(against: [ground], requirement: contrast == .increased ? .body : .text)
        knob = baseKnob
        knobHover = hoveredKnob
        track = resolved[.canvas]
        trackBorder = resolved[.borderSubtle]
    }
}

public struct ScrollViewportStyle: Equatable, Hashable, Sendable {
    public static let `default` = Self()

    public var scrollerChrome: ScrollerChrome
    public var scrollerEdge: ScrollerEdge
    public var elasticity: ScrollElasticity
    public var sizing: ScrollViewportSizing
    public var axes: Axis.Set
    public var indicatorInsets: EdgeInsets
    public var edgeFadeStyle: ScrollEdgeFade?
    public var floatingAccessories: FloatingScrollAccessories
    public var preservesPositionOnLiveResize: Bool
    public var forwardsUnhandledWheelEvents: Bool
    public var flashesLegacyScrollerOnHover: Bool

    public init(
        scrollerChrome: ScrollerChrome = .system,
        scrollerEdge: ScrollerEdge = .automatic,
        elasticity: ScrollElasticity = .automatic,
        sizing: ScrollViewportSizing = .unbounded,
        axes: Axis.Set = .vertical,
        indicatorInsets: EdgeInsets = EdgeInsets(),
        edgeFadeStyle: ScrollEdgeFade? = .automatic,
        floatingAccessories: FloatingScrollAccessories = [],
        preservesPositionOnLiveResize: Bool = true,
        forwardsUnhandledWheelEvents: Bool = false,
        flashesLegacyScrollerOnHover: Bool = true,
    ) {
        self.scrollerChrome = scrollerChrome
        self.scrollerEdge = scrollerEdge
        self.elasticity = elasticity
        self.sizing = sizing
        self.axes = axes
        self.indicatorInsets = indicatorInsets
        self.edgeFadeStyle = edgeFadeStyle
        self.floatingAccessories = floatingAccessories
        self.preservesPositionOnLiveResize = preservesPositionOnLiveResize
        self.forwardsUnhandledWheelEvents = forwardsUnhandledWheelEvents
        self.flashesLegacyScrollerOnHover = flashesLegacyScrollerOnHover
    }

    public static func fitted(
        maxHeight: CGFloat? = nil,
        scrollerChrome: ScrollerChrome = .overlayNoSlot,
        elasticity: ScrollElasticity = .clamped,
    ) -> Self {
        Self(
            scrollerChrome: scrollerChrome,
            elasticity: elasticity,
            sizing: .fitted(maxHeight: maxHeight),
        )
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(scrollerChrome)
        hasher.combine(scrollerEdge)
        hasher.combine(elasticity)
        hasher.combine(sizing)
        hasher.combine(axes.rawValue)
        hasher.combine(indicatorInsets.top)
        hasher.combine(indicatorInsets.leading)
        hasher.combine(indicatorInsets.bottom)
        hasher.combine(indicatorInsets.trailing)
        hasher.combine(edgeFadeStyle)
        hasher.combine(floatingAccessories)
        hasher.combine(preservesPositionOnLiveResize)
        hasher.combine(forwardsUnhandledWheelEvents)
        hasher.combine(flashesLegacyScrollerOnHover)
    }

    @MainActor
    public func preferredAppKitScrollerStyle(systemDefault: NSScroller.Style = NSScroller.preferredScrollerStyle) -> NSScroller.Style {
        switch scrollerChrome {
            case .system: systemDefault
            case .overlayNoSlot, .hidden: .overlay
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var scrollViewportStyle: ScrollViewportStyle = .default
}

extension View {
    public func scrollViewportStyle(_ style: ScrollViewportStyle) -> some View {
        environment(\.scrollViewportStyle, style)
    }
}
