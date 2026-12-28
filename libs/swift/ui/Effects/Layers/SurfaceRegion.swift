public import CoreGraphics
internal import EffectsLayout
internal import Encoding
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct SurfaceRegion: Equatable, Sendable {
    @DefaultedCodable @MemberwiseInit(.public) public struct Arc: Equatable, Sendable {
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

// --- [DOCUMENTS] -----------------------------------------------------------------------

extension SurfaceRegion: Codable {
    private enum CodingKeys: CodingKey { case frame, radii, smoothness, hole, arc, rounding }

    public init(from decoder: any Decoder) throws(any Error) {
        let stated = try decoder.container(keyedBy: CodingKeys.self)
        let radii: [CGFloat] = try stated.decode(forKey: .radii, default: Array(repeating: 0, count: 4))
        self.init(try stated.decode(CGRect.self, forKey: .frame), radii: try RectangleCornerRadii(stated: radii, at: stated.codingPath + [CodingKeys.radii]))
        smoothness = try stated.decode(forKey: .smoothness, default: smoothness)
        hole = try stated.decode(forKey: .hole, default: hole)
        arc = try stated.decodeIfPresent(Arc.self, forKey: .arc)
        rounding = try stated.decode(forKey: .rounding, default: rounding)
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var stated = encoder.container(keyedBy: CodingKeys.self)
        try stated.encode(frame, forKey: .frame)
        try stated.encode(radii.stated, forKey: .radii)
        try stated.encode(smoothness, forKey: .smoothness)
        try stated.encode(hole, forKey: .hole)
        try stated.encodeIfPresent(arc, forKey: .arc)
        try stated.encode(rounding, forKey: .rounding)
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
            rectangle: SIMD4(Float(frame.minX + offset.x), Float(frame.minY + offset.y), Float(frame.width), Float(frame.height)), radii: corners(isRTL: isRTL), part: .zero,
            arc: isRTL ? turns * SIMD2(-1, 1) : turns, hole: Float(hole), rounding: Float(rounding), smoothness: Float(smoothness), range: 0, growth: 0, tracing: .none, first_side: 0, sides: 0,
            reserved: (0, 0))
    }
}
