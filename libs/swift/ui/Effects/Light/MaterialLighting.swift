public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct MaterialLighting: Equatable, Sendable {
    public struct Light: Equatable, Sendable {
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
    }

    public struct Film: Equatable, Sendable {
        public var thickness: Float
        public var refractiveIndex: Float
        public var substrateIndex: Float
        public var strength: Float

        public init(thickness: Float, refractiveIndex: Float, substrateIndex: Float, strength: Float = 1) {
            self.thickness = thickness
            self.refractiveIndex = refractiveIndex
            self.substrateIndex = substrateIndex
            self.strength = strength
        }

        var parameters: SIMD4<Float> { SIMD4(max(thickness, 0), max(refractiveIndex, 1.001), max(substrateIndex, 1.001), min(max(strength, 0), 1)) }
    }

    public var roughness: Float
    public var metalness: Float
    public var anisotropy: Float
    public var clearCoat: Float
    public var coatRoughness: Float
    public var sheen: Float
    public var film: Film?
    public var environment: Float
    public var lights: [Light]

    public init(
        roughness: Float = 0.42, metalness: Float = 0, anisotropy: Float = 0, clearCoat: Float = 0, coatRoughness: Float = 0.18, sheen: Float = 0, film: Film? = nil, environment: Float = 0.36,
        lights: [Light] = [.init(direction: SIMD3(-0.42, -0.41, 0.81), intensity: 2.4, angularRadius: 0.28), .init(direction: SIMD3(0.52, 0.22, 0.82), intensity: 0.7, angularRadius: 0.56)]
    ) {
        self.roughness = roughness
        self.metalness = metalness
        self.anisotropy = anisotropy
        self.clearCoat = clearCoat
        self.coatRoughness = coatRoughness
        self.sheen = sheen
        self.film = film
        self.environment = environment
        self.lights = lights
    }

    func parameters(scale: Float, opacity: Float, output: UInt8, film override: Film?, transfer: Float, context: EffectContext) -> [SIMD4<Float>] {
        let lights = lights.prefix(16)
        return [
            SIMD4(min(max(roughness, 0.05), 1), min(max(metalness, 0), 1), min(max(sheen, 0), 1), max(scale, 0.000001)),
            SIMD4(min(max(anisotropy, -0.99), 0.99), min(max(clearCoat, 0), 1), min(max(coatRoughness, 0.05), 1), transfer), (override ?? film)?.parameters ?? .zero,
            SIMD4(max(environment, 0), Float(lights.count), min(max(opacity, 0), 1), Float(output))
        ]
            + lights.flatMap { light in
                let color = context.resolveLinearSRGB(light.color)
                let intensity = max(light.intensity, 0) * color.w
                return [SIMD4(light.direction, min(max(light.angularRadius, 0), 1)), SIMD4(color.x * intensity, color.y * intensity, color.z * intensity, color.w)]
            }
    }
}
