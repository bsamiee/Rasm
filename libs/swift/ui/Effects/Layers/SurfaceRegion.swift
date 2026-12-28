public import CoreGraphics
internal import EffectsLayout
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct SurfaceRegion: Equatable, Sendable {
    @MemberwiseInit(.public) public struct Arc: Equatable, Sendable {
        public var middle: Angle
        public var width: Angle
    }

    public let frame: CGRect
    public var radii: RectangleCornerRadii
    public var smoothness: CGFloat
    public var hole: CGFloat
    public var arc: Arc?
    public var rounding: CGFloat

    public init(_ frame: CGRect, radii: RectangleCornerRadii = .init(), smoothness: CGFloat = 1, hole: CGFloat = 0, arc: Arc? = nil, rounding: CGFloat = 0) {
        self.frame = frame.standardized
        self.radii = radii
        self.smoothness = smoothness
        self.hole = hole
        self.arc = arc
        self.rounding = rounding
    }

    public init(_ frame: CGRect, radius: CGFloat, smoothness: CGFloat = 1) {
        self.init(frame, radii: .init(topLeading: radius, bottomLeading: radius, bottomTrailing: radius, topTrailing: radius), smoothness: smoothness)
    }

    public static func ring(center: CGPoint, radii: ClosedRange<CGFloat>, arc: Arc? = nil, rounding: CGFloat = 0) -> Self {
        let outer = radii.upperBound
        var ring = Self(CGRect(x: center.x - outer, y: center.y - outer, width: 2 * outer, height: 2 * outer), radius: outer, smoothness: 0)
        (ring.hole, ring.arc, ring.rounding) = (outer > 0 ? radii.lowerBound / outer : 0, arc, rounding)
        return ring
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceRegion {
    internal static func whole(_ size: CGSize, in context: EffectContext) -> Self { Self(CGRect(origin: .zero, size: size), radius: CGFloat(context.theme.cornerRadius)) }

    internal var isDrawable: Bool {
        let placed = !frame.isEmpty && !frame.isInfinite && [frame.minX, frame.minY, frame.width, frame.height].allSatisfy(\.isFinite)
        return placed && hole < 1 && (arc.map { arc in arc.width.radians > 0 } ?? true)
    }

    internal func corners(isRTL: Bool) -> SIMD4<Float> {
        let normal = SIMD4(Float(radii.topLeading), Float(radii.topTrailing), Float(radii.bottomLeading), Float(radii.bottomTrailing))
        return isRTL ? SIMD4(normal.y, normal.x, normal.w, normal.z) : normal
    }

    internal func record(isRTL: Bool, offset: CGPoint = .zero) -> effect_layer_region {
        let turns = arc.map { arc in SIMD2(Float(arc.middle.degrees / 360 + 0.25), Float(arc.width.degrees / 360)) } ?? .zero
        return effect_layer_region(
            rectangle: SIMD4(Float(frame.minX + offset.x), Float(frame.minY + offset.y), Float(frame.width), Float(frame.height)), radii: corners(isRTL: isRTL),
            part: .zero, arc: isRTL ? turns * SIMD2(-1, 1) : turns, hole: Float(min(max(hole, 0), 1)), rounding: Float(max(rounding, 0)), smoothness: Float(min(max(smoothness, 0), 1)),
            range: 0, growth: 0, tracing: .none, first_side: 0, sides: 0, reserved: (0, 0))
    }
}
