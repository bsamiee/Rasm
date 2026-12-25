internal import EffectsLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct MaterialLighting: Equatable, Sendable {
    public struct Light: Equatable, Sendable {
        public static let key = Self(direction: SIMD3(-0.42, -0.41, 0.81), intensity: 2.4, angularRadius: 0.28)

        public var direction: SIMD3<Float>
        public var color: Color
        public var intensity: Float
        public var angularRadius: Float

        public init(direction: SIMD3<Float>, intensity: Float, color: Color = .white, angularRadius: Float = 0.15) {
            self.direction = direction
            self.color = color
            self.intensity = intensity
            self.angularRadius = angularRadius
        }

        internal func bearing(offset: SIMD2<Float> = .zero) -> SIMD4<Float> {
            let aimed = direction + SIMD3(offset.x, offset.y, 0)
            let magnitude = simd_length_squared(aimed)
            let axis = magnitude.isFinite && magnitude > 0 ? aimed / magnitude.squareRoot() : .zero
            return SIMD4(axis, min(max(angularRadius, 0), .pi))
        }

        internal func record(in context: EffectContext) -> FinishLightRecord {
            let resolved = context.resolveLinearSRGB(color)
            return FinishLightRecord(direction: bearing(), color: SIMD4(resolved.x, resolved.y, resolved.z, 0) * (max(intensity, 0) * resolved.w))
        }
    }

    public var roughness: Float
    public var environment: Float
    public var sky: Color
    public var horizon: Color
    public var strip: Color
    public var lights: [Light]

    public init(
        roughness: Float = 0.42, environment: Float = 0.36, lights: [Light] = [.key, .init(direction: SIMD3(0.52, 0.22, 0.82), intensity: 0.7, angularRadius: 0.56)],
        sky: Color = Color(.sRGBLinear, red: 0.39, green: 0.47, blue: 0.59), horizon: Color = Color(.sRGBLinear, red: 0.56, green: 0.42, blue: 0.30),
        strip: Color = Color(.sRGBLinear, white: 0.85)
    ) {
        self.roughness = roughness
        self.environment = environment
        self.lights = lights
        self.sky = sky
        self.horizon = horizon
        self.strip = strip
    }
}
