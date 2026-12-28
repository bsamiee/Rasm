public import CoreGraphics
internal import EffectsLayout
internal import Encoding
public import Foundation
internal import MemberwiseInit
public import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct LayerMaterial: Equatable, Sendable {
    public var surface: metal_surface_properties
    public var tile: Data = Data()
    public var color: EffectColor? = nil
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

    public static func opaque(_ color: EffectColor, roughness: Float = 0.5, index: Float = 1.5) -> Self {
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
    public static let anodizedBlue = metal(conductor_aluminium, roughness: 0.3).brushed(0.42).colored(.light(SIMD4(0.12, 0.47, 0.82, 1)))
    public static let soapFilm = dielectric(index: 1, roughness: 0) { surface in surface.transmission = .one }.filmed(0.3)
    public static let obsidian = opaque(.light(SIMD4(0.01, 0.011, 0.014, 1)), roughness: 0.14)
}

// --- [CHANGES]

extension LayerMaterial {
    public func colored(_ color: EffectColor?, share: Float = 1) -> Self {
        var colored = self
        (colored.color, colored.colorShare) = (color, share)
        return colored
    }

    public func coated(_ color: SIMD3<Float> = .one, share: Float = 1, roughness: Float = 0, index: Float = 1.5) -> Self {
        let coat = SIMD4(simd_clamp(color, .zero, .one), min(max(share, 0), 1))
        return changing(\.coat) { lane, _ in coat[lane] }.changing(\.coat_roughness) { _, _ in min(max(roughness, 0), 1) }.changing(\.coat_ior) { _, _ in max(index, 1) }
    }

    public func filmed(_ micrometers: Float, share: Float = 1, index: Float = 1.333) -> Self {
        changing(\.film_weight) { _, _ in min(max(share, 0), 1) }.changing(\.film_thickness) { _, _ in max(micrometers, 0) }.changing(\.film_ior) { _, _ in max(index, 1) }
    }

    public func brushed(_ share: Float, turned angle: Angle = .zero) -> Self {
        let narrowing = (1 - min(max(share, 0), 1)) * (1 - min(max(share, 0), 1))
        let moment = (1 - narrowing) / (1 + narrowing) * Angle(radians: 2 * angle.radians).direction
        return changing(\.anisotropy) { lane, _ in moment[lane] }
    }

    private func changing<Value>(_ property: KeyPath<metal_surface_properties, Value>, _ change: (_ lane: Int, _ held: Float) -> Float) -> Self {
        let stride = MemoryLayout<Float>.stride
        let first = (MemoryLayout<metal_surface_properties>.offset(of: property) ?? 0) / stride
        let lanes = first..<(first + MemoryLayout<Value>.size / stride)
        var changed = self
        withUnsafeMutableBytes(of: &changed.surface) { bytes in
            lanes.forEach { lane in unsafe bytes.storeBytes(of: change(lane - first, bytes.load(fromByteOffset: lane * stride, as: Float.self)), toByteOffset: lane * stride, as: Float.self) }
        }
        changed.tile.change(lanes) { lane, held in change(lane - first, held) }
        return changed
    }
}

// --- [RECORDS]

extension LayerMaterial {
    internal func drawn(in context: EffectContext, frosted: Float) -> Self {
        let paint = color?.sRGB(in: context) ?? .zero
        let share = min(max(paint.w * colorShare, 0), 1)
        let painted = { (lane: Int, held: Float) in lane < 3 ? held + (paint[lane] - held) * share : held }
        var whole = self
        whole.tile = refusal == nil ? tile : Data(count: MemoryLayout<metal_surface_tile>.size)
        let colored = share > 0 ? whole.changing(\.base, painted).changing(\.conductor, painted).changing(\.transmission, painted) : whole
        return frosted > 0 ? colored.changing(\.roughness) { _, held in max(held, frosted) } : colored
    }

    internal var refusal: RenderingError? { tile.isEmpty || tile.grid != nil ? nil : .refused(.init(.malformed, at: "tile", stating: "The cells of a material do not fill the tile their record states")) }

    internal var steepest: Float { tile.grid?.steepest ?? 0 }
}

extension Data {
    fileprivate var grid: metal_surface_tile? {
        let size = MemoryLayout<metal_surface_tile>.size
        let held: metal_surface_tile? = unsafe count < size ? nil : withUnsafeBytes { bytes in unsafe bytes.loadUnaligned(as: metal_surface_tile.self) }
        return held.flatMap { held in
            let lane = Double(MemoryLayout<UInt32>.size) + Double(MemoryLayout<Float16>.size) * Double(held.columns) * Double(held.rows)
            let isWhole = min(held.columns, held.rows, held.lanes) > 0 && held.lanes <= metal_surface_tile_lanes && min(held.extent.x, held.extent.y) > 0
            return isWhole && Double(size) + Double(held.lanes) * lane == Double(count) ? held : nil
        }
    }

    fileprivate mutating func change(_ places: Range<Int>, _ change: (_ place: Int, _ held: Float) -> Float) {
        let (size, stride) = (MemoryLayout<metal_surface_tile>.size, MemoryLayout<Float16>.stride)
        let lanes = grid.map { held in Int(held.lanes) } ?? 0
        let numbers = unsafe withUnsafeBytes { bytes in (0..<lanes).map { lane in unsafe Int(bytes.loadUnaligned(fromByteOffset: size + lane * MemoryLayout<UInt32>.stride, as: UInt32.self)) } }
        let varying = numbers.enumerated().filter { _, place in places.contains(place) }
        let first = size + lanes * MemoryLayout<UInt32>.stride
        varying.forEach { lane, place in
            unsafe withUnsafeMutableBytes { bytes in
                Swift.stride(from: first + lane * stride, to: bytes.count, by: lanes * stride).forEach { offset in
                    unsafe bytes.storeBytes(of: Float16(change(place, Float(bytes.loadUnaligned(fromByteOffset: offset, as: Float16.self)))), toByteOffset: offset, as: Float16.self)
                }
            }
        }
    }
}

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

extension metal_surface_properties: NativeRecord, @retroactive Decodable, @retroactive Encodable, @retroactive Equatable {}
