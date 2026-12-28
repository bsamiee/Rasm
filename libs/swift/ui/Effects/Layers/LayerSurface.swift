public import CoreGraphics
public import EffectsLayout
internal import MemberwiseInit
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct LayerProfile: Equatable, Sendable {
    public var rise: EffectLength = 0
    public var width: EffectLength = 0
    public var cornerShare: CGFloat = 0
    public var section: effect_layer_section = effect_layer_section_smooth
    public var corners: [field_section_corner] = []
    public var dome: EffectLength = 0
    public var center: LayerPosition = .fixed(.center)
    public var stretch: CGSize = CGSize(width: 1, height: 1)
    public var feather: EffectLength = 0
    public var growth: EffectLength = 0
}

@MemberwiseInit(.public) public struct LayerBacking: Equatable, Sendable {
    public var thickness: EffectLength = 8
    public var distance: EffectLength = 0
    public var frost: EffectLength = 0
    public var roughness: Float = 0
    public var saturation: Float = 1
    public var brightness: Float = 1
    public var opacity: Float = 1
    public var legibility: Float = 0
    public var contrast: ClosedRange<Float> = 0.06...0.44
}

@MemberwiseInit(.public) public struct LayerSurface: Equatable, Sendable {
    public var profile: LayerProfile = LayerProfile()
    public var tilt: LayerTilt = LayerTilt()
    public var front: LayerFace = .plain
    public var back: LayerFace = .plain
    public var material: LayerMaterial = .glass()
    public var backing: LayerBacking = LayerBacking()
    public var content: effect_layer_content = .beneath
    public var lighting: LayerLighting? = nil
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LayerSurface {
    internal var drivers: EffectDriver { [profile.center.drivers, tilt.drivers, front.drivers, back.drivers, lighting?.drivers ?? []].reduce([]) { held, drivers in held.union(drivers) } }

    internal var passes: Bool { backing.opacity > 0 && effect_layer_passes(material.surface, content) }

    internal func solid(showing content: effect_layer_content) -> Self {
        let straight = LayerLamp(placement: .distant(toward: SIMD3(0, 0, 1), radius: .degrees(1)), intensity: .pi)
        return Self(
            profile: LayerProfile(center: profile.center, stretch: profile.stretch, feather: profile.feather, growth: profile.growth), material: .opaque(.theme(\.surface), roughness: 1, index: 1),
            backing: LayerBacking(thickness: 0), content: content, lighting: LayerLighting(lamps: [straight], room: LayerRoom(intensity: 0)))
    }

    internal var colors: Set<Color> { (material.color?.authored ?? []).union(lighting?.colors ?? []) }
}

extension LayerProfile {
    public static func heights(_ heights: [Float]) -> [field_section_corner] {
        heights.enumerated().map { index, height in field_section_corner(place: Float(index) / Float(max(heights.count - 1, 1)), height: height, rounding: 0) }
    }

    internal var drawn: [field_section_corner] {
        switch corners.last {
        case let last? where last.place < 1: corners + [field_section_corner(place: 1, height: last.height, rounding: 0)]
        case .some, nil: corners
        }
    }

    internal func record(of edge: LayerEdge, in frame: EffectFrame, sized own: EffectFrame, corners offset: Int) -> effect_layer_outline {
        let size = frame.bounds.size
        let middle = center.point(in: size, following: frame.context.interaction)
        let share = SIMD2(size.width > 0 ? Float(middle.x / size.width) : 0.5, size.height > 0 ? Float(middle.y / size.height) : 0.5)
        let rows = unsafe field_section_corner_rows(first: nil, count: UInt32(drawn.count), offset: UInt32(offset))
        return unsafe effect_layer_outline(
            source: edge.source, flow: Float(max(edge.flow, 0)), bezel: SIMD2(Float(max(own.points(width), 0)), Float(max(cornerShare, 0))), rise: Float(own.points(rise)), section: section,
            dome: Float(own.points(dome)), center: share, stretch: SIMD2(Float(max(stretch.width, 0x1p-6)), Float(max(stretch.height, 0x1p-6))), feather: Float(max(own.points(feather), 0)),
            growth: Float(own.points(growth)), reserved: 0, corners: rows)
    }
}

extension LayerBacking {
    internal func record(under index: Float, in frame: EffectFrame) -> (backing: effect_layer_backing, roughness: Float) {
        let (thick, away) = (max(frame.points(thickness), 0), max(frame.points(distance), 0))
        let bend = max(index, 1)
        let frosted = effect_layer_roughness(Float(max(frame.points(frost), 0)), Float(hypot(thick / Double(bend) + away, away)), bend, 1)
        let record = effect_layer_backing(
            thickness: Float(thick), distance: Float(away), roughness: max(frosted, min(max(roughness, 0), 1)), saturation: max(saturation, 0), brightness: max(brightness, 0),
            opacity: min(max(opacity, 0), 1), legibility: min(max(legibility, 0), 1), contrast: SIMD2(contrast.lowerBound, contrast.upperBound))
        return (record, frosted)
    }
}

extension effect_layer_section { public static func == (left: Self, right: Self) -> Bool { identical(left, right) } }
