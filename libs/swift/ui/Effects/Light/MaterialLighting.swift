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

    public struct Interior: Equatable, Sendable {
        public var transmission: Float
        public var transmissionColor: Color
        public var transmissionDepth: Float
        public var scattering: Color
        public var scatteringAnisotropy: Float
        public var abbeNumber: Float?
        public var subsurface: Float
        public var subsurfaceColor: Color
        public var subsurfaceRadius: SIMD3<Float>
        public var subsurfaceAnisotropy: Float
        public var thickness: Float
        public var isThinWalled: Bool
        public var emission: Color
        public var luminance: Float

        public init(
            transmission: Float = 0, transmissionColor: Color = .white, transmissionDepth: Float = 0, scattering: Color = .black, scatteringAnisotropy: Float = 0, abbeNumber: Float? = nil,
            subsurface: Float = 0, subsurfaceColor: Color = .white, subsurfaceRadius: SIMD3<Float> = SIMD3(0.001, 0.0005, 0.00025), subsurfaceAnisotropy: Float = 0, thickness: Float = 0.01,
            isThinWalled: Bool = false, emission: Color = .white, luminance: Float = 0
        ) {
            self.transmission = transmission
            self.transmissionColor = transmissionColor
            self.transmissionDepth = transmissionDepth
            self.scattering = scattering
            self.scatteringAnisotropy = scatteringAnisotropy
            self.abbeNumber = abbeNumber
            self.subsurface = subsurface
            self.subsurfaceColor = subsurfaceColor
            self.subsurfaceRadius = subsurfaceRadius
            self.subsurfaceAnisotropy = subsurfaceAnisotropy
            self.thickness = thickness
            self.isThinWalled = isThinWalled
            self.emission = emission
            self.luminance = luminance
        }
    }

    public var interior: Interior
    public var backdrop: Color
    public var backdropIntensity: Float
    public var whiteLuminance: Float
    public var diffuseRoughness: Float
    public var roughness: Float
    public var haze: Float
    public var hazeSpread: Float
    public var retroreflection: Float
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
        exteriorRefractiveIndex: Float = 1, interior: Interior = .init(), backdrop: Color = .white, backdropIntensity: Float = 0, whiteLuminance: Float = 203, haze: Float = 0, hazeSpread: Float = 0,
        retroreflection: Float = 0
    ) {
        self.interior = interior
        self.backdrop = backdrop
        self.backdropIntensity = backdropIntensity
        self.whiteLuminance = whiteLuminance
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
        self.haze = haze
        self.hazeSpread = hazeSpread
        self.retroreflection = retroreflection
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
        let studio = FinishStudioRecord(
            sky: context.resolveLinearSRGB(sky), horizon: context.resolveLinearSRGB(horizon), strip: context.resolveLinearSRGB(strip),
            backdrop: Self.tint(backdrop, max(backdropIntensity, 0), in: context), view: SIMD4(view, 0), exteriorIOR: max(exteriorRefractiveIndex, 1), environment: max(environment, 0),
            roughnessFromSlope: max(roughnessFromSlope, 0), lights: UInt32(emitters.count), samples: max(samples, 1), sampleOffset: sampleOffset, sampleSeed: sampleSeed,
            whiteLuminance: max(whiteLuminance, 1))
        return Data(elements: [studio]) + Data(elements: emitters)
    }

    internal func record(
        layers: (film: Film?, coat: Float, metalness: Float), origin: SIMD3<Float>, scale: Float, opacity: Float, seed: UInt32, reliefStrength: Float, projectedScale: Float, projection: SIMD4<Float>,
        context: EffectContext
    ) -> SurfaceFinishRecord {
        let unit: (Float) -> Float = { min(max($0, 0), 1) }
        let film = layers.film ?? film
        let index = layers.film?.substrateIndex ?? refractiveIndex
        let radius = pointwiseMax(interior.subsurfaceRadius, .zero)
        let reflectance = Self.tint(.white, unit(metalness ?? layers.metalness), in: context)
        let surface = SurfaceProperties(
            base: SIMD4(repeating: 1), conductor: reflectance, edge: MTLPackedFloat3Make(1, 1, 1), diffuseRoughness: unit(diffuseRoughness),
            specular: Self.tint(specularTint, 1, in: context), roughness: unit(roughness), ior: index.isFinite ? max(index, 1) : 1.5, anisotropy: Self.moment(anisotropy, .zero),
            haze: unit(haze), hazeSpread: unit(hazeSpread), retroreflection: unit(retroreflection), opacity: unit(opacity),
            transmission: Self.tint(interior.transmissionColor, unit(interior.transmission), in: context),
            scattering: Self.tint(interior.scattering, min(max(interior.scatteringAnisotropy, -1), 1), in: context), transmissionDepth: max(interior.transmissionDepth, 0),
            dispersion: interior.abbeNumber.map { 1 / max($0, 1) } ?? 0, thickness: max(interior.thickness, 0), thinWall: interior.isThinWalled ? 1 : 0,
            subsurface: Self.tint(interior.subsurfaceColor, unit(interior.subsurface), in: context), subsurfaceRadius: SIMD4(radius, min(max(interior.subsurfaceAnisotropy, -1), 1)),
            coat: Self.tint(coatTint, unit(clearCoat ?? layers.coat), in: context), coatRoughness: unit(coatRoughness), coatIOR: max(coatRefractiveIndex, 1),
            coatAnisotropy: Self.moment(coatAnisotropy, coatRotation), coatDarkening: unit(coatDarkening), coatThickness: 0, fuzzRoughness: unit(sheenRoughness),
            filmWeight: unit(film?.strength ?? 0), fuzz: Self.tint(sheenTint, unit(sheen), in: context), filmThickness: max(film?.thicknessMicrometers ?? 0, 0),
            filmIOR: max(film?.refractiveIndex ?? 1, 1), conductorWeight: 1, reserved: 0, emission: Self.tint(interior.emission, max(interior.luminance, 0), in: context))
        return SurfaceFinishRecord(
            surface: surface, origin: SIMD4(origin, 0), projection: projection, scale: scale.isFinite && scale > 0 ? scale : 0.000001,
            projectedScale: projectedScale.isFinite && projectedScale > 0 ? projectedScale : 1, reliefStrength: reliefStrength.isFinite ? max(reliefStrength, 0) : 1, time: Float(context.time),
            seed: seed, reserved: (0, 0, 0))
    }

    private static func moment(_ anisotropy: Float, _ rotation: Angle) -> SIMD2<Float> {
        let narrowing = pow(1 - min(max(abs(anisotropy), 0), 1), 2)
        let strength = (1 - narrowing) / (1 + narrowing) * (anisotropy < 0 ? -1 : 1)
        return strength * SIMD2(Float(cos(2 * rotation.radians)), Float(sin(2 * rotation.radians)))
    }

    private static func tint(_ color: Color, _ weight: Float, in context: EffectContext) -> SIMD4<Float> {
        let value = context.resolveLinearSRGB(color)
        let reflectance = simd_mix(SIMD3<Float>(repeating: 1), SIMD3(value.x, value.y, value.z), SIMD3(repeating: value.w))
        return SIMD4(simd_clamp(reflectance, .zero, SIMD3(repeating: 1)), weight)
    }
}
