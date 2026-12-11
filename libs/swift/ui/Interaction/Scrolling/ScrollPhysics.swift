public import AppKit
public import Appearance
public import Color
internal import CoreGraphics
public import Motion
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

public struct ScrollSnapSolver: Equatable, Hashable, Sendable {
    // --- [TYPES]

    public enum Mode: Equatable, Hashable, Sendable {
        case detents([CGFloat], magneticThreshold: CGFloat = 0)
        case stride(CGFloat, offset: CGFloat = 0)
        case magneticEdges(threshold: CGFloat)
    }

    // --- [STATE]

    public let mode: Mode
    public let decelerationRate: Double

    public init(mode: Mode, decelerationRate: Double = 0.998) {
        self.mode = mode
        self.decelerationRate = decelerationRate.isFinite && decelerationRate > 0 && decelerationRate < 1 ? decelerationRate : 0.998
    }

    // --- [RESOLUTION]

    public func projectedOffset(from offset: CGFloat, velocity: CGFloat) -> CGFloat {
        guard offset.isFinite else { return 0 }
        guard velocity.isFinite, velocity != 0 else { return offset }
        let momentum = QuarticMomentum(initialVelocity: Double(velocity))
        let exponentialTail = (Double(velocity) / 1000.0) * decelerationRate / (1.0 - decelerationRate)
        let blended = 0.5 * (momentum.totalOffset + exponentialTail)
        return offset + CGFloat(blended)
    }

    public func resolveTarget(
        proposedOffset: CGFloat,
        velocity: CGFloat,
        containerLength: CGFloat,
        contentLength: CGFloat,
    ) -> CGFloat {
        let maxOffset = max(0, contentLength.isFinite && containerLength.isFinite ? contentLength - containerLength : 0)
        let clamped = min(max(proposedOffset.isFinite ? proposedOffset : 0, 0), maxOffset)
        let projected = min(max(projectedOffset(from: clamped, velocity: velocity), 0), maxOffset)
        switch mode {
            case .detents(let detents, let threshold):
                let nearest =
                    detents.lazy
                    .filter(\.isFinite)
                    .map { min(max($0, 0), maxOffset) }
                    .min { lhs, rhs in (abs(lhs - projected), lhs) < (abs(rhs - projected), rhs) } ?? clamped
                return !(threshold > 0) || abs(nearest - clamped) <= threshold || abs(velocity) > 0 ? nearest : clamped
            case .stride(let step, let offset):
                guard step.isFinite, step > 0, offset.isFinite else { return clamped }
                let index = ((projected - offset) / step).rounded()
                return min(max(offset + index * step, 0), maxOffset)
            case .magneticEdges(let threshold):
                guard maxOffset > 0, threshold.isFinite, threshold > 0 else { return clamped }
                return switch projected {
                    case ...threshold: 0
                    case (maxOffset - threshold)...: maxOffset
                    default: clamped
                }
        }
    }
}

public struct ScrollOverscrollProjection: Equatable, Hashable, Sendable {
    public let rubberBand: RubberBand

    public init(resistance: Double = RubberBand.defaultResistance) {
        rubberBand = RubberBand(resistance: resistance)
    }

    public func clampedOffset(
        for proposed: CGFloat,
        viewportLength: CGFloat,
        contentLength: CGFloat,
        allowsElasticity: Bool,
    ) -> CGFloat {
        guard proposed.isFinite else { return 0 }
        let maxOffset = max(0, contentLength.isFinite && viewportLength.isFinite ? contentLength - viewportLength : 0)
        let clamped = min(max(proposed, 0), maxOffset)
        return allowsElasticity
            ? clamped + CGFloat(rubberBand.offset(for: Double(proposed - clamped), dimension: Double(max(1, viewportLength))))
            : clamped
    }
}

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
        knob = theme.colors.muted.color(for: colorScheme, contrast: contrast)
        knobHover = theme.colors.secondary.color(for: colorScheme, contrast: contrast)
        track = theme.colors.canvas.color(for: colorScheme, contrast: contrast)
        trackBorder = theme.colors.borderSubtle.color(for: colorScheme, contrast: contrast)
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

// --- [COMPOSITION] ---------------------------------------------------------------------

extension ScrollSnapSolver {
    public func apply(to target: inout ScrollTarget, context: ScrollTargetBehaviorContext, axes: Axis.Set) {
        if axes.contains(.vertical) {
            target.rect.origin.y = resolveTarget(
                proposedOffset: target.rect.origin.y,
                velocity: context.velocity.dy,
                containerLength: context.containerSize.height,
                contentLength: context.contentSize.height,
            )
        }
        if axes.contains(.horizontal) {
            target.rect.origin.x = resolveTarget(
                proposedOffset: target.rect.origin.x,
                velocity: context.velocity.dx,
                containerLength: context.containerSize.width,
                contentLength: context.contentSize.width,
            )
        }
    }
}

public struct DetentScrollTargetBehavior: ScrollTargetBehavior, Sendable {
    public let solver: ScrollSnapSolver
    public let axes: Axis.Set

    public init(detents: [CGFloat], axes: Axis.Set = .vertical, magneticThreshold: CGFloat = 0) {
        solver = ScrollSnapSolver(mode: .detents(detents, magneticThreshold: magneticThreshold))
        self.axes = axes
    }

    public init(stride: CGFloat, offset: CGFloat = 0, axes: Axis.Set = .vertical) {
        solver = ScrollSnapSolver(mode: .stride(stride, offset: offset))
        self.axes = axes
    }

    public func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
        solver.apply(to: &target, context: context, axes: axes)
    }
}

public struct MagneticEdgeScrollTargetBehavior: ScrollTargetBehavior, Sendable {
    public let solver: ScrollSnapSolver
    public let axes: Axis.Set

    public init(threshold: CGFloat = 24, axes: Axis.Set = [.vertical, .horizontal]) {
        solver = ScrollSnapSolver(mode: .magneticEdges(threshold: threshold))
        self.axes = axes
    }

    public func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
        solver.apply(to: &target, context: context, axes: axes)
    }
}

extension ScrollTargetBehavior where Self == DetentScrollTargetBehavior {
    public static func detents(_ detents: [CGFloat], axes: Axis.Set = .vertical, magneticThreshold: CGFloat = 0) -> Self {
        DetentScrollTargetBehavior(detents: detents, axes: axes, magneticThreshold: magneticThreshold)
    }

    public static func stride(_ step: CGFloat, offset: CGFloat = 0, axes: Axis.Set = .vertical) -> Self {
        DetentScrollTargetBehavior(stride: step, offset: offset, axes: axes)
    }
}

extension ScrollTargetBehavior where Self == MagneticEdgeScrollTargetBehavior {
    public static func magneticEdges(threshold: CGFloat = 24, axes: Axis.Set = [.vertical, .horizontal]) -> Self {
        MagneticEdgeScrollTargetBehavior(threshold: threshold, axes: axes)
    }
}
