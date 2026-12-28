public import CoreGraphics
internal import EffectsLayout
internal import Encoding
public import Foundation
internal import MemberwiseInit
internal import ParametersLayout
internal import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct LayerMaterial: Equatable, Sendable {
    public var surface: shading_surface_properties
    public var tile: Data = Data()
    public var color: EffectColor? = nil
    public var colorShare: Float = 1
    public var glints: SIMD2<Float> = .zero
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LayerMaterial {
    public static func library(_ surface: shading_surface_properties, pointsPerMeter: CGFloat) -> Self { Self(surface: effect_layer_material(surface, Float(pointsPerMeter))) }

    public static func glass(
        _ substance: shading_dielectric = shading_dielectric.n_bk7, roughness: Float = 0, passing color: SIMD3<Float> = .one, over depth: CGFloat = 8, dispersion: Float = 1,
        cloudiness: SIMD3<Float> = .zero
    ) -> Self {
        let (index, inverseAbbe) = substance.index.indexAndInverseAbbe
        return dielectric(index: index, roughness: roughness) { surface in
            surface.transmission = SIMD4(color, 1)
            surface.transmission_depth = Float(depth)
            surface.dispersion = inverseAbbe * dispersion
            surface.scattering = SIMD4(simd_clamp(cloudiness, .zero, .one), 0)
        }
    }

    public static func metal(_ conductor: shading_conductor, roughness: Float = 0.2) -> Self {
        let (head, edge) = (conductor.reflectance, conductor.edge)
        return metal(SIMD3(head.x, head.y, head.z), edge: SIMD3(edge.x, edge.y, edge.z), roughness: roughness)
    }

    public static func metal(_ reflectance: SIMD3<Float>, edge: SIMD3<Float> = .one, roughness: Float = 0.2) -> Self {
        dielectric(index: shading_surface_properties.dielectric.ior, roughness: roughness) { surface in
            surface.conductor = SIMD4(reflectance, 1)
            surface.edge = packed_float3(edge)
        }
    }

    public static func opaque(_ color: EffectColor, roughness: Float = 0.5, index: Float = 1.5) -> Self { dielectric(index: index, roughness: roughness).colored(color) }

    private static func dielectric(index: Float, roughness: Float, _ change: (inout shading_surface_properties) -> Void = { _ in }) -> Self {
        var surface = shading_surface_properties.dielectric
        (surface.ior, surface.roughness) = (index, roughness)
        change(&surface)
        return Self(surface: surface)
    }

    public static let chrome = metal(shading_conductor.chromium, roughness: 0.08)
    public static let brushedAluminum = metal(shading_conductor.aluminium, roughness: 0.28).brushed(0.65)
    public static let titanium = metal(shading_conductor.titanium_evaporated, roughness: 0.34).brushed(0.45)
    public static let gold = metal(shading_conductor.gold, roughness: 0.2).brushed(0.2)
    public static let copper = metal(shading_conductor.copper, roughness: 0.26).brushed(0.35)
    public static let bronze = metal(shading_conductor.brass_90_10, roughness: 0.36).brushed(0.4)
    public static let satinSteel = metal(shading_conductor.austenitic_steel, roughness: 0.32).brushed(0.5)
    public static let roseGold = metal(SIMD3(0.92, 0.57, 0.51), roughness: 0.22).brushed(0.22)
    public static let gunmetal = metal(SIMD3(0.24, 0.26, 0.31), roughness: 0.38).brushed(0.3)
    public static let anodizedBlue = metal(shading_conductor.aluminium, roughness: 0.3).brushed(0.42).colored(.light(SIMD4(0.12, 0.47, 0.82, 1)))
    public static let soapFilm = dielectric(index: 1, roughness: 0) { surface in surface.transmission = .one }.filmed(0.3)
    public static let obsidian = opaque(.light(SIMD4(0.01, 0.011, 0.014, 1)), roughness: 0.14)

    public func colored(_ color: EffectColor?, share: Float = 1) -> Self {
        var colored = self
        (colored.color, colored.colorShare) = (color, share)
        return colored
    }

    public func coated(_ color: SIMD3<Float> = .one, share: Float = 1, roughness: Float = 0, index: Float = 1.5) -> Self {
        stating(\.coat, SIMD4(color, share)).stating(\.coat_roughness, roughness).stating(\.coat_ior, index)
    }

    public func filmed(_ micrometers: Float, share: Float = 1, index: Float = 1.333) -> Self { stating(\.film_weight, share).stating(\.film_thickness, micrometers).stating(\.film_ior, index) }

    public func brushed(_ share: Float, turned angle: Angle = .zero) -> Self {
        stating(\.anisotropy, shading_surface_anisotropy_stretch(min(max(share, 0), 1)) * Angle(radians: 2 * angle.radians).direction)
    }

    private func stating<Value>(_ member: WritableKeyPath<shading_surface_properties, Value>, _ value: Value) -> Self {
        let first = MemoryLayout<shading_surface_properties>.place(of: member)
        var stated = self
        stated.surface[keyPath: member] = value
        stated.tile.leave(first..<(first + MemoryLayout<Value>.size))
        return stated
    }

    internal var refusal: RenderingError? {
        tile.isEmpty || tile.grid != nil ? nil : .refused(.init(.malformed, at: "tile", stating: "The cells of a material do not fill the tile their record states"))
    }

    internal var cells: Data { tile.grid == nil ? Data() : tile }
}

extension Data {
    fileprivate var grid: shading_surface_tile? {
        let size = MemoryLayout<shading_surface_tile>.size
        let held: shading_surface_tile? = unsafe count < size ? nil : withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: shading_surface_tile.self) }
        return held.flatMap { held in
            let lane = Double(MemoryLayout<UInt32>.size) + Double(MemoryLayout<Float16>.size) * Double(held.columns) * Double(held.rows)
            let isWhole = min(held.columns, held.rows, held.lanes) > 0 && held.lanes <= shading_surface_tile_lanes && min(held.extent.x, held.extent.y) > 0
            return isWhole && Double(size) + Double(held.lanes) * lane == Double(count) ? held : nil
        }
    }

    fileprivate mutating func leave(_ member: Range<Int>) {
        let (size, stride) = (MemoryLayout<shading_surface_tile>.size, MemoryLayout<UInt32>.stride)
        let unread = UInt32(MemoryLayout<shading_surface_properties>.place(of: \.reserved) / stride)
        let numbers = Swift.stride(from: size, to: size + Int(grid?.lanes ?? 0) * stride, by: stride)
        unsafe withUnsafeMutableBytes { bytes in
            numbers.filter { place in unsafe member.contains(Int(bytes.loadUnaligned(fromByteOffset: place, as: UInt32.self)) * stride) }.forEach { place in
                unsafe bytes.storeBytes(of: unread, toByteOffset: place, as: UInt32.self)
            }
        }
    }
}

extension shading_optical_index {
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
