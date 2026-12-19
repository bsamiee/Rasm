internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI
internal import simd

// --- [MODELS] --------------------------------------------------------------------------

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
            return SIMD4(axis, min(max(angularRadius, 0), 1))
        }

        internal func record(in context: EffectContext) -> FinishLightRecord {
            let resolved = context.resolveLinearSRGB(color)
            return FinishLightRecord(direction: bearing(), color: SIMD4(resolved.x, resolved.y, resolved.z, 0) * (max(intensity, 0) * resolved.w))
        }
    }

    public struct Film: Equatable, Sendable {
        public var thicknessMicrometers: Float
        public var refractiveIndex: Float
        public var substrateIndex: Float
        public var strength: Float

        public init(thicknessMicrometers: Float, refractiveIndex: Float, substrateIndex: Float, strength: Float = 1) {
            self.thicknessMicrometers = thicknessMicrometers
            self.refractiveIndex = refractiveIndex
            self.substrateIndex = substrateIndex
            self.strength = strength
        }

        fileprivate func record(opacity: Float = 1) -> FinishFilmRecord {
            FinishFilmRecord(
                thickness: max(thicknessMicrometers, 0), refractiveIndex: max(refractiveIndex, 1.001), substrateIndex: max(substrateIndex, 1.001),
                strength: min(max(strength, 0), 1) * min(max(opacity, 0), 1))
        }

        public func encode(
            base: any MTLTexture, thicknessAndCosine: any MTLTexture, to output: any MTLTexture, into graph: inout PassGraph, opacity: Float = 1, context: EffectContext = .idle,
            sourceColorSpace: PixelColorSpace? = nil
        ) throws(RenderingError) {
            try output.validateWrite(inputs: [base, thicknessAndCosine], device: graph.commandQueue.device)
            let record = FilmMapRecord(
                film: self.record(opacity: opacity), source: (sourceColorSpace ?? context.destination).stored(in: base.pixelFormat).displayEncoding,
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
    public var sky: Color
    public var horizon: Color
    public var strip: Color
    public var roughnessFromSlope: Float
    public var refractiveIndex: Float
    public var lights: [Light]

    public init(
        roughness: Float = 0.42, metalness: Float = 0, anisotropy: Float = 0, clearCoat: Float = 0, coatRoughness: Float = 0.18, sheen: Float = 0, film: Film? = nil, environment: Float = 0.36,
        lights: [Light] = [.key, .init(direction: SIMD3(0.52, 0.22, 0.82), intensity: 0.7, angularRadius: 0.56)], sky: Color = Color(.sRGBLinear, red: 0.39, green: 0.47, blue: 0.59),
        horizon: Color = Color(.sRGBLinear, red: 0.56, green: 0.42, blue: 0.30), strip: Color = Color(.sRGBLinear, white: 0.85), roughnessFromSlope: Float = 0.18, refractiveIndex: Float = 1.5
    ) {
        self.roughness = roughness
        self.metalness = metalness
        self.anisotropy = anisotropy
        self.clearCoat = clearCoat
        self.coatRoughness = coatRoughness
        self.sheen = sheen
        self.film = film
        self.environment = environment
        self.sky = sky
        self.horizon = horizon
        self.strip = strip
        self.roughnessFromSlope = roughnessFromSlope
        self.refractiveIndex = refractiveIndex
        self.lights = lights
    }

    internal static let lightCapacity = 16

    internal func lights(in context: EffectContext) -> [FinishLightRecord] { lights.prefix(Self.lightCapacity).map { $0.record(in: context) } }

    internal func record(
        film override: Film?, origin: SIMD3<Float>, scale: Float, opacity: Float, seed: UInt32, reliefStrength: Float, projectedScale: Float, projection: SIMD4<Float>, lightCount: UInt32,
        illuminated: Bool, context: EffectContext
    ) -> SurfaceFinishRecord {
        let index = Double(refractiveIndex.isFinite ? max(refractiveIndex, 1) : 1.5)
        let reflectance = (index - 1) / (index + 1)
        return SurfaceFinishRecord(
            film: (override ?? film)?.record() ?? FinishFilmRecord(thickness: 0, refractiveIndex: 1, substrateIndex: 1, strength: 0), origin: SIMD4(origin, 0),
            sky: illuminated ? context.resolveLinearSRGB(sky) : .zero, horizon: illuminated ? context.resolveLinearSRGB(horizon) : .zero, strip: illuminated ? context.resolveLinearSRGB(strip) : .zero,
            scale: scale.isFinite && scale > 0 ? scale : 0.000001, opacity: min(max(opacity, 0), 1), roughness: min(max(roughness, 0.05), 1), metalness: min(max(metalness, 0), 1),
            anisotropy: min(max(anisotropy, -0.99), 0.99), clearCoat: min(max(clearCoat, 0), 1), coatRoughness: min(max(coatRoughness, 0.05), 1), sheen: min(max(sheen, 0), 1),
            environment: max(environment, 0), roughnessFromSlope: max(roughnessFromSlope, 0), lights: lightCount, seed: seed, time: Float(context.time),
            dielectric_f0: Float(reflectance * reflectance), relief_strength: reliefStrength.isFinite ? max(reliefStrength, 0) : 1,
            projected_scale: projectedScale.isFinite && projectedScale > 0 ? projectedScale : 1, projection: projection)
    }
}
