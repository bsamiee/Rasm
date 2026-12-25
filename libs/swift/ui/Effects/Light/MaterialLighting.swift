internal import EffectsLayout
internal import Foundation
@unsafe @preconcurrency public import Metal
public import Rendering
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

    public var diffuseRoughness: Float
    public var roughness: Float
    public var metalness: Float?
    public var anisotropy: Float
    public var specularTint: Color
    public var clearCoat: Float?
    public var coatTint: Color
    public var coatAnisotropy: Float
    public var coatRotation: Angle
    public var sheenTint: Color
    public var sheenRoughness: Float
    public var exteriorRefractiveIndex: Float
    public var coatRoughness: Float
    public var coatRefractiveIndex: Float
    public var coatDarkening: Float
    public var sheen: Float
    public var film: Film?
    public var environment: Float
    public var sky: Color
    public var horizon: Color
    public var strip: Color
    public var roughnessFromSlope: Float
    public var refractiveIndex: Float
    public var lights: [Light]
    public var viewDirection: SIMD3<Float>
    public var samples: UInt32
    public var sampleOffset: UInt32
    public var sampleSeed: UInt32

    public init(
        roughness: Float = 0.42, metalness: Float? = nil, anisotropy: Float = 0, clearCoat: Float? = nil, coatRoughness: Float = 0.18, sheen: Float = 0, film: Film? = nil, environment: Float = 0.36,
        lights: [Light] = [.key, .init(direction: SIMD3(0.52, 0.22, 0.82), intensity: 0.7, angularRadius: 0.56)], sky: Color = Color(.sRGBLinear, red: 0.39, green: 0.47, blue: 0.59),
        horizon: Color = Color(.sRGBLinear, red: 0.56, green: 0.42, blue: 0.30), strip: Color = Color(.sRGBLinear, white: 0.85), roughnessFromSlope: Float = 1, refractiveIndex: Float = 1.5,
        diffuseRoughness: Float = 0, coatRefractiveIndex: Float = 1.5, coatDarkening: Float = 1, viewDirection: SIMD3<Float> = SIMD3(0, 0, 1), samples: UInt32 = 8, sampleOffset: UInt32 = 0,
        sampleSeed: UInt32 = 0, specularTint: Color = .white, coatTint: Color = .white, coatAnisotropy: Float = 0, coatRotation: Angle = .zero, sheenTint: Color = .white, sheenRoughness: Float = 0.5,
        exteriorRefractiveIndex: Float = 1
    ) {
        self.diffuseRoughness = diffuseRoughness
        self.coatRefractiveIndex = coatRefractiveIndex
        self.coatDarkening = coatDarkening
        self.viewDirection = viewDirection
        self.samples = samples
        self.sampleOffset = sampleOffset
        self.sampleSeed = sampleSeed
        self.specularTint = specularTint
        self.coatTint = coatTint
        self.coatAnisotropy = coatAnisotropy
        self.coatRotation = coatRotation
        self.sheenTint = sheenTint
        self.sheenRoughness = sheenRoughness
        self.exteriorRefractiveIndex = exteriorRefractiveIndex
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

    internal func studio(in context: EffectContext) -> Data {
        let length = simd_length(viewDirection)
        let view = length.isFinite && length > 0 ? viewDirection / length : SIMD3<Float>(0, 0, 1)
        let emitters = lights.map { $0.record(in: context) }.filter { SIMD3($0.direction.x, $0.direction.y, $0.direction.z) != .zero && $0.color != .zero }
        func tint(_ color: Color, _ parameter: Float) -> SIMD4<Float> {
            let value = context.resolveLinearSRGB(color)
            let reflectance = simd_mix(SIMD3<Float>(repeating: 1), SIMD3(value.x, value.y, value.z), SIMD3(repeating: value.w))
            return SIMD4(simd_clamp(reflectance, .zero, SIMD3(repeating: 1)), parameter)
        }
        let studio = FinishStudioRecord(
            sky: context.resolveLinearSRGB(sky), horizon: context.resolveLinearSRGB(horizon), strip: context.resolveLinearSRGB(strip), view: SIMD4(view, 0),
            specular: tint(specularTint, max(exteriorRefractiveIndex, 1)), coat: tint(coatTint, min(max(coatAnisotropy, 0), 1)), fuzz: tint(sheenTint, min(max(sheenRoughness, 0), 1)),
            coatRotation: SIMD2(Float(cos(coatRotation.radians)), Float(sin(coatRotation.radians))), sampleOffset: sampleOffset, sampleSeed: sampleSeed, environment: max(environment, 0),
            roughnessFromSlope: max(roughnessFromSlope, 0), lights: UInt32(emitters.count), samples: min(max(samples, 1), 256))
        return Data(elements: [studio]) + Data(elements: emitters)
    }

    internal func record(
        layers: (film: Film?, coat: Float, metalness: Float), origin: SIMD3<Float>, scale: Float, opacity: Float, seed: UInt32, reliefStrength: Float, projectedScale: Float, projection: SIMD4<Float>,
        context: EffectContext
    ) -> SurfaceFinishRecord {
        let index = Double(refractiveIndex.isFinite ? max(refractiveIndex, 1) : 1.5)
        let reflectance = (index - 1) / (index + 1)
        return SurfaceFinishRecord(
            film: (layers.film ?? film)?.record() ?? FinishFilmRecord(thickness: 0, refractiveIndex: 1, substrateIndex: 1, strength: 0), origin: SIMD4(origin, 0),
            scale: scale.isFinite && scale > 0 ? scale : 0.000001, opacity: min(max(opacity, 0), 1), roughness: min(max(roughness, 0), 1), metalness: min(max(metalness ?? layers.metalness, 0), 1),
            anisotropy: min(max(anisotropy, -1), 1), clearCoat: min(max(clearCoat ?? layers.coat, 0), 1), coatRoughness: min(max(coatRoughness, 0), 1), sheen: min(max(sheen, 0), 1),
            diffuseRoughness: min(max(diffuseRoughness, 0), 1), coatIOR: max(coatRefractiveIndex, 1), coatDarkening: min(max(coatDarkening, 0), 1), seed: seed, time: Float(context.time),
            dielectricF0: Float(reflectance * reflectance), reliefStrength: reliefStrength.isFinite ? max(reliefStrength, 0) : 1,
            projectedScale: projectedScale.isFinite && projectedScale > 0 ? projectedScale : 1, projection: projection)
    }
}
