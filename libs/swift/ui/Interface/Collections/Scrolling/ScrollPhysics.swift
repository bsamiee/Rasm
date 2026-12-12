public import AppKit
public import Color
internal import CoreGraphics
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
        switch (offset.isFinite, velocity.isFinite && velocity != 0) {
        case (false, _): return 0
        case (true, false): return offset
        case (true, true):
            let momentum = QuarticMomentum(initialVelocity: Double(velocity))
            let exponentialTail = Double(velocity) / 1000 * decelerationRate / (1 - decelerationRate)
            return offset + CGFloat(0.5 * (momentum.totalOffset + exponentialTail))
        }
    }

    public func resolveTarget(proposedOffset: CGFloat, velocity: CGFloat, containerLength: CGFloat, contentLength: CGFloat) -> CGFloat {
        let length = contentLength.isFinite && containerLength.isFinite ? max(0, contentLength - max(0, containerLength)) : 0
        let current = min(max(proposedOffset.isFinite ? proposedOffset : 0, 0), length)
        let projected = min(max(projectedOffset(from: current, velocity: velocity), 0), length)
        switch mode {
        case .detents(let detents, let threshold):
            let nearest = detents.lazy.filter(\.isFinite).map { min(max($0, 0), length) }.min { left, right in (abs(left - projected), left) < (abs(right - projected), right) } ?? current
            return !(threshold > 0) || abs(nearest - current) <= threshold || (velocity.isFinite && velocity != 0) ? nearest : current
        case .stride(let step, let offset) where step.isFinite && step > 0 && offset.isFinite:
            let index = ((projected - offset) / step).rounded()
            let target = offset.addingProduct(index, step)
            return target.isFinite ? min(max(target, 0), length) : current
        case .magneticEdges(let threshold) where length > 0 && threshold.isFinite && threshold > 0:
            let toStart = projected
            let toEnd = length - projected
            return min(toStart, toEnd) <= threshold ? (toStart <= toEnd ? 0 : length) : current
        case .stride, .magneticEdges: return current
        }
    }
}

extension RubberBand {
    public func clampedOffset(for proposed: CGFloat, viewportLength: CGFloat, contentLength: CGFloat, allowsElasticity: Bool) -> CGFloat {
        let valid = proposed.isFinite && viewportLength.isFinite && contentLength.isFinite ? proposed : nil
        return valid.map { proposed in
            let clamped = min(max(proposed, 0), max(0, contentLength - max(0, viewportLength)))
            return allowsElasticity ? clamped + offset(for: proposed - clamped, dimension: viewportLength) : clamped
        } ?? 0
    }
}

public struct FloatingScrollAccessories: OptionSet, Hashable, Sendable {
    public static let leadingGutter = Self(rawValue: 1 << 0)
    public static let trailingMinimap = Self(rawValue: 1 << 1)
    public static let topHeader = Self(rawValue: 1 << 2)
    public static let bottomFooter = Self(rawValue: 1 << 3)

    public let rawValue: UInt8

    public init(rawValue: UInt8) { self.rawValue = rawValue }
}

public struct ScrollerPalette: Equatable, Hashable, Sendable {
    public let knob: PerceptualColor
    public let knobHover: PerceptualColor
    public let track: PerceptualColor
    public let trackBorder: PerceptualColor

    public init(theme: Theme, colorScheme: ColorScheme, contrast: ColorSchemeContrast = .standard) {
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
        scrollerChrome: ScrollerChrome = .system, scrollerEdge: ScrollerEdge = .automatic, elasticity: ScrollElasticity = .automatic, sizing: ScrollViewportSizing = .unbounded,
        axes: Axis.Set = .vertical, indicatorInsets: EdgeInsets = EdgeInsets(), edgeFadeStyle: ScrollEdgeFade? = .automatic, floatingAccessories: FloatingScrollAccessories = [],
        preservesPositionOnLiveResize: Bool = true, forwardsUnhandledWheelEvents: Bool = false, flashesLegacyScrollerOnHover: Bool = true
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

    public static func fitted(maxHeight: CGFloat? = nil, scrollerChrome: ScrollerChrome = .overlayNoSlot, elasticity: ScrollElasticity = .clamped) -> Self {
        Self(scrollerChrome: scrollerChrome, elasticity: elasticity, sizing: .fitted(maxHeight: maxHeight))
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

    @MainActor public func preferredAppKitScrollerStyle(systemDefault: NSScroller.Style = NSScroller.preferredScrollerStyle) -> NSScroller.Style {
        switch scrollerChrome {
        case .system: systemDefault
        case .overlayNoSlot, .hidden: .overlay
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var scrollViewportStyle: ScrollViewportStyle = .default }

extension View { public func scrollViewportStyle(_ style: ScrollViewportStyle) -> some View { environment(\.scrollViewportStyle, style) } }

// --- [COMPOSITION] ---------------------------------------------------------------------

extension ScrollSnapSolver {
    public func apply(to target: inout ScrollTarget, context: ScrollTargetBehaviorContext, axes: Axis.Set) {
        let x = target.rect.origin.x
        let y = target.rect.origin.y
        let horizontal =
            axes.contains(.horizontal) ? resolveTarget(proposedOffset: x, velocity: context.velocity.dx, containerLength: context.containerSize.width, contentLength: context.contentSize.width) : x
        let vertical =
            axes.contains(.vertical) ? resolveTarget(proposedOffset: y, velocity: context.velocity.dy, containerLength: context.containerSize.height, contentLength: context.contentSize.height) : y
        target.rect.origin = CGPoint(x: horizontal, y: vertical)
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

    public func updateTarget(_ target: inout ScrollTarget, context: TargetContext) { solver.apply(to: &target, context: context, axes: axes) }
}

public struct MagneticEdgeScrollTargetBehavior: ScrollTargetBehavior, Sendable {
    public let solver: ScrollSnapSolver
    public let axes: Axis.Set

    public init(threshold: CGFloat = 24, axes: Axis.Set = [.vertical, .horizontal]) {
        solver = ScrollSnapSolver(mode: .magneticEdges(threshold: threshold))
        self.axes = axes
    }

    public func updateTarget(_ target: inout ScrollTarget, context: TargetContext) { solver.apply(to: &target, context: context, axes: axes) }
}

extension ScrollTargetBehavior where Self == DetentScrollTargetBehavior {
    public static func detents(_ detents: [CGFloat], axes: Axis.Set = .vertical, magneticThreshold: CGFloat = 0) -> Self {
        DetentScrollTargetBehavior(detents: detents, axes: axes, magneticThreshold: magneticThreshold)
    }

    public static func stride(_ step: CGFloat, offset: CGFloat = 0, axes: Axis.Set = .vertical) -> Self { DetentScrollTargetBehavior(stride: step, offset: offset, axes: axes) }
}

extension ScrollTargetBehavior where Self == MagneticEdgeScrollTargetBehavior {
    public static func magneticEdges(threshold: CGFloat = 24, axes: Axis.Set = [.vertical, .horizontal]) -> Self { MagneticEdgeScrollTargetBehavior(threshold: threshold, axes: axes) }
}
