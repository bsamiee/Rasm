public import CoreGraphics
public import EffectsLayout
internal import MemberwiseInit
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct LayerProfile: Equatable, Sendable {
    public var rise: CGFloat = 0
    public var width: CGFloat = 0
    public var cornerShare: CGFloat = 0
    public var section: effect_layer_section = effect_layer_section_smooth
    public var dome: CGFloat = 0
    public var center: LayerPosition = .fixed(.center)
    public var stretch: CGSize = CGSize(width: 1, height: 1)
    public var feather: CGFloat = 0
}

@MemberwiseInit(.public) public struct LayerBacking: Equatable, Sendable {
    public var thickness: CGFloat = 8
    public var distance: CGFloat = 0
    public var roughness: Float = 0
    public var saturation: Float = 1
    public var brightness: Float = 1
    public var opacity: Float = 1
    public var legibility: Float = 0
    public var contrast: ClosedRange<Float> = 0.06...0.44
}

@MemberwiseInit(.public) public struct LayerMaterial: Equatable, Sendable {
    public var surface: metal_surface_properties
    public var glints: SIMD2<Float> = .zero
}

@MemberwiseInit(.public) public struct LayerSurface: Equatable, Sendable {
    public var profile: LayerProfile = LayerProfile()
    public var front: effect_layer_face = effect_layer_face()
    public var back: effect_layer_face = effect_layer_face()
    public var material: LayerMaterial = .glass()
    public var backing: LayerBacking = LayerBacking()
    public var content: effect_layer_content = .beneath
    public var lighting: LayerLighting? = nil
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MATERIALS]

extension LayerMaterial {
    public static func == (left: Self, right: Self) -> Bool { left.glints == right.glints && identical(left.surface, right.surface) }

    public static func library(_ surface: metal_surface_properties, pointsPerMeter: CGFloat) -> Self { Self(surface: effect_layer_material(surface, Float(pointsPerMeter))) }

    public static func glass(
        _ substance: metal_dielectric = dielectric_n_bk7, roughness: Float = 0, passing color: SIMD3<Float> = .one, over depth: CGFloat = 8, dispersion: Float = 1, cloudiness: SIMD3<Float> = .zero
    ) -> Self {
        let (index, inverseAbbe) = substance.index.indexAndInverseAbbe
        return Self.dielectric(index: index, roughness: roughness) { surface in
            surface.transmission = SIMD4(simd_clamp(color, .zero, .one), 1)
            surface.transmission_depth = Float(max(depth, 0))
            surface.dispersion = inverseAbbe * max(dispersion, 0)
            surface.scattering = SIMD4(simd_clamp(cloudiness, .zero, .one), 0)
        }
    }

    public static func metal(_ reflectance: SIMD3<Float>, edge: SIMD3<Float> = .one, roughness: Float = 0.2) -> Self {
        dielectric(index: metal_surface_properties_dielectric.ior, roughness: roughness) { surface in
            surface.conductor = SIMD4(reflectance, 1)
            surface.edge = packed_float3(x: edge.x, y: edge.y, z: edge.z)
        }
    }

    public static func opaque(_ color: SIMD3<Float>, roughness: Float = 0.5, index: Float = 1.5) -> Self {
        dielectric(index: index, roughness: roughness) { surface in surface.base = SIMD4(simd_clamp(color, .zero, .one), 1) }
    }

    public func coated(_ color: SIMD3<Float> = .one, share: Float = 1, roughness: Float = 0, index: Float = 1.5) -> Self {
        var coated = self
        coated.surface.coat = SIMD4(simd_clamp(color, .zero, .one), min(max(share, 0), 1))
        (coated.surface.coat_roughness, coated.surface.coat_ior) = (min(max(roughness, 0), 1), max(index, 1))
        return coated
    }

    private static func dielectric(index: Float, roughness: Float, _ change: (inout metal_surface_properties) -> Void) -> Self {
        var surface = metal_surface_properties_dielectric
        (surface.ior, surface.roughness) = (max(index, 1), min(max(roughness, 0), 1))
        change(&surface)
        return Self(surface: surface)
    }
}

extension metal_refractive_index {
    fileprivate var indexAndInverseAbbe: (index: Float, inverseAbbe: Float) {
        let (red, yellow, blue) = (index(at: 0.6563), index(at: 0.5876), index(at: 0.4861))
        return (yellow, yellow > 1 ? (blue - red) / (yellow - 1) : 0)
    }
}

// --- [RECORDS]

extension LayerProfile {
    internal func record(source: effect_layer_outline_source, flow: CGFloat, in size: CGSize, following context: EffectContext) -> effect_layer_outline {
        let middle = center.point(in: size, following: context.interaction)
        let share = SIMD2(size.width > 0 ? Float(middle.x / size.width) : 0.5, size.height > 0 ? Float(middle.y / size.height) : 0.5)
        return effect_layer_outline(
            source: source, flow: Float(max(flow, 0)), bezel: SIMD2(Float(max(width, 0)), Float(max(cornerShare, 0))), rise: Float(rise), section: section, dome: Float(dome), center: share,
            stretch: SIMD2(Float(max(stretch.width, 0x1p-6)), Float(max(stretch.height, 0x1p-6))), feather: Float(max(feather, 0)))
    }
}

extension LayerBacking {
    internal var record: effect_layer_backing {
        effect_layer_backing(
            thickness: Float(max(thickness, 0)), distance: Float(max(distance, 0)), roughness: min(max(roughness, 0), 1), saturation: max(saturation, 0), brightness: max(brightness, 0),
            opacity: min(max(opacity, 0), 1), legibility: min(max(legibility, 0), 1), contrast: SIMD2(contrast.lowerBound, contrast.upperBound))
    }
}

extension effect_layer_section { public static func == (left: Self, right: Self) -> Bool { identical(left, right) } }
extension effect_layer_face { public static func == (left: Self, right: Self) -> Bool { identical(left, right) } }

extension effect_layer_face {
    internal var height: Float { abs(pressing.depth) + abs(swell.depth) + abs(brushing.depth) + (relief.source == .none ? 0 : abs(relief.depth)) }
}
