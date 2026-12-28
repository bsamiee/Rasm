public import CoreGraphics
public import EffectsLayout
internal import MemberwiseInit
public import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct LayerMaterial: Equatable, Sendable {
    public var surface: metal_surface_properties
    public var color: LayerColor? = nil
    public var colorShare: Float = 1
    public var glints: SIMD2<Float> = .zero
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SUBSTANCES]

extension LayerMaterial {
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

    public static func metal(_ conductor: metal_conductor, roughness: Float = 0.2) -> Self {
        let (head, edge) = (conductor.reflectance, conductor.edge)
        return metal(SIMD3(head.x, head.y, head.z), edge: SIMD3(edge.x, edge.y, edge.z), roughness: roughness)
    }

    public static func metal(_ reflectance: SIMD3<Float>, edge: SIMD3<Float> = .one, roughness: Float = 0.2) -> Self {
        dielectric(index: metal_surface_properties_dielectric.ior, roughness: roughness) { surface in
            surface.conductor = SIMD4(reflectance, 1)
            surface.edge = packed_float3(x: edge.x, y: edge.y, z: edge.z)
        }
    }

    public static func opaque(_ color: LayerColor, roughness: Float = 0.5, index: Float = 1.5) -> Self {
        var opaque = dielectric(index: index, roughness: roughness) { _ in }
        opaque.color = color
        return opaque
    }

    private static func dielectric(index: Float, roughness: Float, _ change: (inout metal_surface_properties) -> Void) -> Self {
        var surface = metal_surface_properties_dielectric
        (surface.ior, surface.roughness) = (max(index, 1), min(max(roughness, 0), 1))
        change(&surface)
        return Self(surface: surface)
    }
}

// --- [METALS]

extension LayerMaterial {
    public static let chrome = metal(conductor_chromium, roughness: 0.08)
    public static let brushedAluminum = metal(conductor_aluminium, roughness: 0.28).brushed(0.65)
    public static let titanium = metal(conductor_titanium_evaporated, roughness: 0.34).brushed(0.45)
    public static let gold = metal(conductor_gold, roughness: 0.2).brushed(0.2)
    public static let copper = metal(conductor_copper, roughness: 0.26).brushed(0.35)
    public static let bronze = metal(conductor_brass_90_10, roughness: 0.36).brushed(0.4)
    public static let satinSteel = metal(conductor_austenitic_steel, roughness: 0.32).brushed(0.5)
    public static let roseGold = metal(SIMD3(0.92, 0.57, 0.51), roughness: 0.22).brushed(0.22)
    public static let gunmetal = metal(SIMD3(0.24, 0.26, 0.31), roughness: 0.38).brushed(0.3)
    public static let anodizedBlue = metal(conductor_aluminium, roughness: 0.3).brushed(0.42).colored(.stated(Color(.sRGBLinear, red: 0.12, green: 0.47, blue: 0.82)))
    public static let soapFilm = dielectric(index: 1, roughness: 0) { surface in surface.transmission = .one }.filmed(0.3)
    public static let obsidian = opaque(.stated(Color(.sRGBLinear, red: 0.01, green: 0.011, blue: 0.014)), roughness: 0.14)
}

// --- [CHANGES]

extension LayerMaterial {
    public func colored(_ color: LayerColor?, share: Float = 1) -> Self {
        var colored = self
        (colored.color, colored.colorShare) = (color, share)
        return colored
    }

    public func coated(_ color: SIMD3<Float> = .one, share: Float = 1, roughness: Float = 0, index: Float = 1.5) -> Self {
        var coated = self
        coated.surface.coat = SIMD4(simd_clamp(color, .zero, .one), min(max(share, 0), 1))
        (coated.surface.coat_roughness, coated.surface.coat_ior) = (min(max(roughness, 0), 1), max(index, 1))
        return coated
    }

    public func filmed(_ micrometers: Float, share: Float = 1, index: Float = 1.333) -> Self {
        var filmed = self
        (filmed.surface.film_weight, filmed.surface.film_thickness, filmed.surface.film_ior) = (min(max(share, 0), 1), max(micrometers, 0), max(index, 1))
        return filmed
    }

    public func brushed(_ share: Float, turned angle: Angle = .zero) -> Self {
        var brushed = self
        let narrowing = (1 - min(max(share, 0), 1)) * (1 - min(max(share, 0), 1))
        brushed.surface.anisotropy = (1 - narrowing) / (1 + narrowing) * Angle(radians: 2 * angle.radians).direction
        return brushed
    }
}

// --- [RECORDS]

extension LayerMaterial {
    internal func record(in context: EffectContext) -> metal_surface_properties {
        let paint = color?.linear(in: context) ?? .zero
        let painted = { (held: SIMD4<Float>) in SIMD4(simd_mix(held.lowHalf3, SIMD3(paint.x, paint.y, paint.z), SIMD3(repeating: min(max(paint.w * colorShare, 0), 1))), held.w) }
        var record = surface
        (record.base, record.conductor, record.transmission) = (painted(surface.base), painted(surface.conductor), painted(surface.transmission))
        return record
    }
}

extension SIMD4<Float> { fileprivate var lowHalf3: SIMD3<Float> { SIMD3(x, y, z) } }

extension metal_refractive_index {
    internal func index(at wavelength: Float) -> Float {
        let squared = wavelength * wavelength
        let strengths = SIMD4(strengths.x, strengths.y, strengths.z, strengths.w)
        let resonances = SIMD4(resonances.x, resonances.y, resonances.z, resonances.w)
        return (1 + (strengths * squared / (squared - resonances)).sum()).squareRoot() + (cauchy.x + cauchy.y / squared) / squared
    }

    fileprivate var indexAndInverseAbbe: (index: Float, inverseAbbe: Float) {
        let (red, yellow, blue) = (index(at: 0.6563), index(at: 0.5876), index(at: 0.4861))
        return (yellow, yellow > 1 ? (blue - red) / (yellow - 1) : 0)
    }
}

extension metal_surface_properties: NativeRecord {}
