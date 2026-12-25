internal import EffectsLayout
internal import MemberwiseInit
internal import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct MaterialLighting: Equatable, Sendable {
    @MemberwiseInit(.public) public struct Light: Equatable, Sendable {
        public static let key = Self(direction: SIMD3(-0.42, -0.41, 0.81), intensity: 2.4, angularRadius: 0.28)

        public var direction: SIMD3<Float>
        public var intensity: Float
        public var color: Color = .white
        public var angularRadius: Float = 0.15

        internal func bearing(offset: SIMD2<Float> = .zero) -> SIMD4<Float> {
            let aimed = direction + SIMD3(offset.x, offset.y, 0)
            let magnitude = simd_length_squared(aimed)
            let axis = magnitude.isFinite && magnitude > 0 ? aimed / magnitude.squareRoot() : .zero
            return SIMD4(axis, min(max(angularRadius, 0), .pi))
        }

        internal func record(in context: EffectContext) -> FinishLight {
            let resolved = context.resolveLinearSRGB(color)
            return FinishLight(direction: bearing(), color: SIMD4(resolved.x, resolved.y, resolved.z, 0) * (max(intensity, 0) * resolved.w))
        }
    }

    public var roughness: Float = 0.42
    public var environment: Float = 0.36
    public var lights: [Light] = [.key, .init(direction: SIMD3(0.52, 0.22, 0.82), intensity: 0.7, angularRadius: 0.56)]
    public var sky: Color = Color(.sRGBLinear, red: 0.39, green: 0.47, blue: 0.59)
    public var horizon: Color = Color(.sRGBLinear, red: 0.56, green: 0.42, blue: 0.30)
    public var strip: Color = Color(.sRGBLinear, white: 0.85)
    public var ground: Float = 0.25

    internal func studio(in context: EffectContext) -> StudioLight {
        let radiance = { (color: Color) in
            let value = context.resolveLinearSRGB(color) * max(environment, 0)
            return PackedFloat3(x: value.x * value.w, y: value.y * value.w, z: value.z * value.w)
        }
        return StudioLight(
            sky: radiance(sky), ground: max(ground, 0), horizon: radiance(horizon), horizonHeight: -0.18, softbox: radiance(strip), softboxSide: -0.37, horizonWidth: 0.12, softboxWidth: 0.11)
    }
}
