public import CoreGraphics
public import EffectsLayout
internal import Encoding
internal import MemberwiseInit
internal import Rendering
public import ShadingLayout
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct LayerProfile: Equatable, Sendable {
    public var rise: EffectLength = 0
    public var width: EffectLength = 0
    public var cornerShare: CGFloat = 0
    public var section: effect_layer_section = .smooth
    public var corners: [field_section_corner] = []
    public var dome: EffectLength = 0
    public var center: LayerPosition = .fixed(.center)
    public var stretch: CGSize = CGSize(width: 1, height: 1)
    public var feather: EffectLength = 0
    public var growth: EffectLength = 0
}

@DefaultedCodable @MemberwiseInit(.public) public struct LayerTilt: Equatable, Sendable {
    public var lean: CGVector = .zero
    public var toward: LayerPosition? = nil
    public var reach: CGFloat = 0.3
    public var rocking: CGFloat = 0
    public var cyclesPerSecond: Double = 0.15
}

@DefaultedCodable @MemberwiseInit(.public) public struct LayerBacking: Equatable, Sendable {
    public var thickness: EffectLength = 8
    public var distance: EffectLength = 0
    public var frost: EffectLength = 0
    public var roughness: Float = 0
    public var saturation: Float = 1
    public var brightness: Float = 1
    public var opacity: Float = 1
    public var legibility: Float = 0
    public var contrast: ClosedRange<Float> = 0.06...0.44
    public var across: metal_wrap_mode_code = .clamp
    public var down: metal_wrap_mode_code = .clamp
}

@DefaultedCodable @MemberwiseInit(.public) public struct LayerSurface: Equatable, Sendable {
    public var profile: LayerProfile = LayerProfile()
    public var tilt: LayerTilt = LayerTilt()
    public var front: LayerFace = LayerFace()
    public var back: LayerFace = LayerFace()
    public var material: LayerMaterial = .glass()
    public var backing: LayerBacking = LayerBacking()
    public var content: effect_layer_content = .beneath
    public var lighting: LayerLighting? = nil
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LayerSurface {
    internal var drivers: EffectDriver { EffectDriver([profile.center.drivers, tilt.drivers, front.drivers, back.drivers, lighting?.drivers ?? []]) }

    internal var colors: [EffectColor] { [material.color].compactMap(\.self) + (lighting?.colors ?? []) }

    internal var passes: Bool { backing.opacity > 0 && effect_layer_passes(material.surface, content) }

    internal func solid(showing content: effect_layer_content) -> Self {
        Self(
            profile: LayerProfile(center: profile.center, stretch: profile.stretch, feather: profile.feather, growth: profile.growth), material: .opaque(.theme(\.surface), roughness: 1, index: 1),
            backing: LayerBacking(thickness: 0), content: content, lighting: .falling(.one, from: .distant(toward: SIMD3(0, 0, 1), radius: .degrees(1))))
    }

    @unsafe internal func body(around edge: LayerEdge, covering own: EffectFrame, in frame: EffectFrame, lit light: effect_layer_light) -> (record: effect_layer_body, tile: Data) {
        let (backing, frosted) = backing.record(under: material.surface.ior, in: own)
        let worn = material.drawn(in: frame.context, frosted: frosted)
        let record = unsafe effect_layer_body(
            material: worn.surface, backing: backing, light: light, outline: profile.record(of: edge, in: frame, sized: own), front: front.record(in: own), back: back.record(in: own),
            glints: material.glints, content: content, regions: 0, styles: 0, lines: 0, lean: tilt.slope(in: frame), tile: 0, rise: worn.steepest)
        return unsafe (record, worn.tile)
    }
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

    @unsafe fileprivate func record(of edge: LayerEdge, in frame: EffectFrame, sized own: EffectFrame) -> effect_layer_outline {
        unsafe effect_layer_outline(
            source: edge.source, flow: Float(edge.flow), bezel: SIMD2(Float(own.points(width)), Float(cornerShare)), rise: Float(own.points(rise)), section: section, dome: Float(own.points(dome)),
            center: center.share(in: frame), stretch: SIMD2(Float(stretch.width), Float(stretch.height)), feather: Float(own.points(feather)), growth: Float(own.points(growth)), reserved: 0,
            corners: field_section_corner_rows())
    }
}

extension LayerTilt {
    fileprivate var drivers: EffectDriver { (toward?.drivers ?? []).union(rocking != 0 && cyclesPerSecond != 0 ? .clock : []) }

    fileprivate func slope(in frame: EffectFrame) -> SIMD2<Float> {
        let share = toward?.share(in: frame) ?? SIMD2(repeating: 0.5)
        let swing = Angle(degrees: 360 * frame.context.cycle(cyclesPerSecond)).direction * Float(rocking)
        return SIMD2(Float(lean.dx), Float(lean.dy)) + Float(reach) * (1 - 2 * share) + swing
    }
}

extension LayerPosition {
    fileprivate func share(in frame: EffectFrame) -> SIMD2<Float> {
        let (size, place) = (frame.bounds.size, point(in: frame.bounds.size, following: frame.context.interaction))
        return SIMD2(size.width > 0 ? Float(place.x / size.width) : 0.5, size.height > 0 ? Float(place.y / size.height) : 0.5)
    }
}

extension LayerBacking {
    fileprivate func record(under index: Float, in frame: EffectFrame) -> (backing: effect_layer_backing, roughness: Float) {
        let (thick, away, bend) = (frame.points(thickness), frame.points(distance), max(index, 1))
        let frosted = effect_layer_roughness(Float(max(frame.points(frost), 0)), Float(hypot(thick / Double(bend) + away, away)), bend, 1)
        let record = effect_layer_backing(
            thickness: Float(thick), distance: Float(away), roughness: max(frosted, roughness), saturation: saturation, brightness: brightness, opacity: opacity, legibility: legibility,
            contrast: contrast.ends)
        return (record, frosted)
    }
}
