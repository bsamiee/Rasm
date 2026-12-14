internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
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

        internal var record: FinishFilmRecord {
            FinishFilmRecord(thickness: max(thickness, 0), refractiveIndex: max(refractiveIndex, 1.001), substrateIndex: max(substrateIndex, 1.001), strength: min(max(strength, 0), 1))
        }

        public func encode(
            base: any MTLTexture, thicknessAndCosine: any MTLTexture, to output: any MTLTexture, into graph: inout PassGraph, opacity: Float = 1, context: EffectContext = .idle,
            sourceColorSpace: PixelColorSpace? = nil
        ) throws(RenderingError) {
            try output.validateField(inputs: [base, thicknessAndCosine], device: graph.commandQueue.device)
            var film = record
            film.strength *= min(max(opacity, 0), 1)
            let record = FilmMapRecord(
                film: film, source: (sourceColorSpace ?? context.destination).stored(in: base.pixelFormat).displayEncoding,
                destination: context.destination.stored(in: output.pixelFormat).displayEncoding)
            try EffectLibrary.encode([EffectLibrary.pass("film_map", textures: [output, base, thicknessAndCosine], buffers: [.value(record)])], into: &graph)
        }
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

    internal static let lightCapacity = 16

    internal func lights(in context: EffectContext) -> [FinishLightRecord] {
        lights.prefix(Self.lightCapacity).map { light in
            let color = context.resolveLinearSRGB(light.color)
            return FinishLightRecord(
                direction: SIMD4(light.direction, 0), color: SIMD4(color.x, color.y, color.z, 0) * (max(light.intensity, 0) * color.w), angularRadius: min(max(light.angularRadius, 0), 1))
        }
    }

    internal func record(coverage: CoverageField, film override: Film?, origin: SIMD3<Float>, scale: Float, opacity: Float, seed: UInt32, time: Double) -> SurfaceFinishRecord {
        SurfaceFinishRecord(
            coverage: coverage.record, film: (override ?? film)?.record ?? FinishFilmRecord(thickness: 0, refractiveIndex: 1, substrateIndex: 1, strength: 0), origin: SIMD4(origin, 0),
            scale: max(scale, 0.000001), opacity: min(max(opacity, 0), 1), roughness: min(max(roughness, 0.05), 1), metalness: min(max(metalness, 0), 1), anisotropy: min(max(anisotropy, -0.99), 0.99),
            clearCoat: min(max(clearCoat, 0), 1), coatRoughness: min(max(coatRoughness, 0.05), 1), sheen: min(max(sheen, 0), 1), environment: max(environment, 0),
            lights: UInt32(min(lights.count, Self.lightCapacity)), seed: seed, time: Float(time))
    }
}
