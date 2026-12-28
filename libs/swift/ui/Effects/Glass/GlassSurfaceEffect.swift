internal import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import Imaging
internal import MemberwiseInit
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public enum GlassEffect: Sendable {
    @MemberwiseInit(.public) public struct Transmission: Equatable, Sendable {
        public var transmittance: SIMD3<Float> = SIMD3(0.86, 0.90, 0.95)
        public var recess: Color = .black
        public var recessOpacity: Float = 1

        internal static let clear = Self(transmittance: SIMD3(repeating: 1), recessOpacity: 0)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension metal_lens_glass {
    internal var held: Self { Self(curve: curve, index: index.isFinite && index > 0 ? max(1, index) : 0, spread: spread.isFinite ? max(0, spread) : 0) }

    fileprivate var steepest: Float {
        let blue = curve.index(at: visible_light.shortest)
        let strongest = (index > 0 ? index : blue) + spread * (blue - curve.index(at: visible_light.longest))
        return max(strongest * strongest - 1, 0).squareRoot()
    }
}

extension metal_lens_glass { public static func == (left: Self, right: Self) -> Bool { identical(left, right) } }

extension MaterialLighting {
    internal var glassLightColors: [Color] { lights.map(\.color) + [sky, horizon, strip] }

    internal func illumination(in context: EffectContext, reflectance: SIMD2<Float> = SIMD2(0, 1), overriding color: Color? = nil) -> (record: shader_illumination, lamps: Data) {
        let tint = color.map(context.resolveLinearSRGB)
        let lamps = lights.compactMap { light -> shader_finish_light? in
            switch light.bearing() {
            case let direction where direction.z > 0 && light.intensity.isFinite && light.intensity > 0:
                return tint.map { tint in shader_finish_light(direction: direction, color: SIMD4(tint.x, tint.y, tint.z, 0) * (light.intensity * tint.w)) } ?? light.record(in: context)
            default: return nil
            }
        }.prefix(Int(shader_most_lamps))
        let key = lamps.first?.direction ?? .zero
        let edge = SIMD2(key.x, key.y)
        let length = simd_length(edge)
        let record = shader_illumination(
            studio: studio(in: context), roughness: min(max(0.05, roughness), 1), lamps: UInt32(lamps.count), reflectance: pointwiseMax(reflectance, .zero),
            bearing: length > 0 ? edge / length : .zero, shade: 0.35)
        return (record, Data(elements: Array(lamps)))
    }

    internal func glass(
        in context: EffectContext, lens: metal_lens_glass, reflectance: SIMD2<Float> = SIMD2(0, 1), transmission: GlassEffect.Transmission, scattering: Float = 0, thickness: Float, lift: Float = 0,
        frost: Float = 0, rim: Float = 0, shadow: Float = 0, opacity: Float = 1, overriding color: Color? = nil
    ) -> GlassBody {
        let room = illumination(in: context, reflectance: reflectance, overriding: color)
        let clear = simd_clamp(transmission.transmittance, .zero, .one)
        let record = shader_glass(
            room: room.record, lens: lens, transmittance: .init(clear), scattering: scattering, thickness: thickness, lift: lift, frost: frost, rim: rim,
            recess: min(max(transmission.recessOpacity, 0), 1), shadow: shadow, opacity: opacity)
        return GlassBody(record: record, lamps: room.lamps, recess: record.recess > 0 ? context.resolveRGBA(transmission.recess) : .zero)
    }
}

internal struct GlassBody {
    internal let record: shader_glass
    internal let lamps: Data

    fileprivate let recess: SIMD4<Float>

    internal func reach(height: Float? = nil, minimum: Float = 0, spread: (Float) -> Float = { _ in 0 }) -> CGSize {
        let shift = (height ?? record.thickness) * record.lens.steepest + record.lift * Float(shader_widest_glass_exit)
        return .square(max(minimum, shift + max(record.frost, spread(shift))))
    }

    internal func draw(
        _ function: some EffectFunction, _ surface: some BitwiseCopyable, tint: SIMD4<Float> = .zero, rim: SIMD4<Float> = .zero, shadow: SIMD4<Float> = .zero, images: [Image?] = [],
        reach: CGSize? = nil
    ) -> EffectDraw { EffectDraw(function, surface, payload: lamps, colors: [tint, rim, recess, shadow], images: images, reach: reach ?? self.reach()) }
}
