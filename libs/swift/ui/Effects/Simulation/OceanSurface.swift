internal import EffectsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct OceanSurface: Equatable, Sendable {
    @MemberwiseInit(.public) public struct SeaState: Hashable, Sendable {
        public var wind: SIMD2<Float>
        public var fetch: Float
        public var depth: Float
        public var sizes: SIMD3<Float> = SIMD3(28, 99, 361)
        public var resolution: Int = 128
        public var seed: UInt32 = 0
        public var minimumWindSpeed: Float = 0.3
        public var peakEnhancement: Float = 3.3
        public var directionalSpread: Float = 3
        public var isotropicShare: Float = 0.05
    }

    private final class Field: Sendable {
        let spectrum: PreparedTextures
        let waves: any MTLTexture
        let rows: any MTLTexture
        let foam: TextureExchange?
        let drawn = Mutex<Double?>(nil)

        init(spectrum: any MTLTexture, waves: any MTLTexture, rows: any MTLTexture, foam: TextureExchange?) {
            self.spectrum = PreparedTextures([spectrum])
            self.waves = waves
            self.rows = rows
            self.foam = foam
        }
    }

    public var sea: SeaState
    public var sun: SIMD3<Float>
    public var choppiness: Float = 0.85
    public var foam: Float = 0.52
    public var waterRoughness: Float = 0.05
    public var waterColor: Color = Color(red: 0.015, green: 0.16, blue: 0.19)
    public var foamColor: Color = .white
    public var camera: BackgroundCamera = .init(direction: SIMD3(0, -0.22, 1))
    public var observer: SIMD3<Float> = SIMD3(0, 0, 3)
    public var sunlight: Float = 4
    public var foamHalfLife: Float = 0
    public var breakingCompression: ClosedRange<Float> = 0.26...0.92
    public var foamDrift: SIMD2<Float> = .zero
    public var refractiveIndex: Float = 1.333
    public var waterAbsorption: SIMD3<Float> = .zero
    public var horizonSoftness: Angle = .radians(0.025)

    private var isValid: Bool {
        let reals = [sea.wind.x, sea.wind.y, sea.fetch, sea.depth, sea.peakEnhancement, sea.directionalSpread, sea.sizes.z, sea.minimumWindSpeed, choppiness, foamHalfLife, foamDrift.x, foamDrift.y]
        let isSized = (16...1024).contains(sea.resolution) && sea.resolution.nonzeroBitCount == 1 && sea.sizes.x > 0 && sea.sizes.x < sea.sizes.y && sea.sizes.y < sea.sizes.z
        let isWindy = sea.minimumWindSpeed > 0 && sea.peakEnhancement >= 1 && sea.directionalSpread >= 0 && (0...1).contains(sea.isotropicShare)
        return reals.allSatisfy(\.isFinite) && isSized && isWindy && foamHalfLife >= 0
    }

    private func field(session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError) -> Field {
        let side = sea.resolution
        let bands = OceanSpectrumRecord.bandCount
        let maps = bands * OceanEvolutionRecord.waveMapsPerBand
        let field = try session.resources(of: Self.self, for: (sea, foamHalfLife > 0), in: graph) { allocator throws(RenderingError) in
            func layered(_ slices: Int, _ label: String, _ format: MTLPixelFormat = .rgba16Float) throws(RenderingError) -> any MTLTexture {
                try allocator.texture(width: side, height: side, pixelFormat: format, label: label, slices: slices)
            }
            let foam: TextureExchange? = try foamHalfLife > 0 ? TextureExchange(layered(bands, "Ocean foam 0", .r16Float), layered(bands, "Ocean foam 1", .r16Float)) : nil
            return try Field(spectrum: layered(bands, "Ocean spectrum"), waves: layered(maps, "Ocean wave maps"), rows: layered(maps, "Ocean Fourier rows"), foam: foam)
        }
        let parameters = OceanSpectrumRecord(
            sizes: sea.sizes, wind: sea.wind, fetch: max(sea.fetch, 1), depth: max(sea.depth, 0.01), minimumWindSpeed: sea.minimumWindSpeed, peakEnhancement: sea.peakEnhancement,
            directionalSpread: sea.directionalSpread, isotropicShare: sea.isotropicShare, seed: sea.seed)
        let grid = Pass.Grid.threads(MTLSize(width: side, height: side, depth: bands))
        try field.spectrum.fill(in: &graph, label: "Effects.Ocean.spectrum", [EffectLibrary.pass("seed_ocean_spectrum", textures: field.spectrum.textures, buffers: [.value(parameters)], grid: grid)])
        return field
    }

    @discardableResult public func waves(at time: Double, session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError) -> (maps: any MTLTexture, foam: (any MTLTexture)?) {
        let seconds = Float(time)
        try RenderingError.require(isValid && seconds.isFinite && breakingCompression.lowerBound < breakingCompression.upperBound, .parameters)
        let field = try field(session: session, into: &graph)
        let butterflies = sea.resolution / OceanEvolutionRecord.fftRadix
        let group = MTLSize(width: butterflies, height: min(sea.resolution, max(1, 32 / butterflies)), depth: 1)
        let lines = Pass.Grid.threads(MTLSize(width: butterflies, height: sea.resolution, depth: field.waves.arrayLength), threadsPerThreadgroup: group)
        let motion = OceanEvolutionRecord(sizes: sea.sizes, time: SIMD2(seconds, Float(time - Double(seconds))), depth: max(sea.depth, 0.01), choppiness: max(choppiness, 0))
        let transforms = [
            EffectLibrary.pass("evolve_ocean_rows_\(sea.resolution)", textures: [field.rows] + field.spectrum.textures, buffers: [.value(motion)], grid: lines),
            EffectLibrary.pass("transform_ocean_columns_\(sea.resolution)", textures: [field.waves, field.rows], grid: lines)
        ]
        let last = field.drawn.withLock { drawn in drawn }.flatMap { drawn in drawn <= time ? drawn : nil }
        try graph.prepare(
            field.waves, onSubmission: { field.drawn.withLock { drawn in drawn = time } },
            { graph throws(RenderingError) in
                let foam = field.foam.map { pair in graph.exchange(pair) }.map { held, next in
                    let elapsed = last.map { drawn in time - drawn } ?? 0
                    let retention = Float(exp2(-elapsed / Double(foamHalfLife)))
                    let record = OceanFoamRecord(
                        sizes: sea.sizes, displacement: SIMD2<Float>(SIMD2<Double>(foamDrift) * elapsed), breaking: SIMD2(breakingCompression.lowerBound, breakingCompression.upperBound),
                        retention: retention)
                    let grid = Pass.Grid.threads(MTLSize(width: next.width, height: next.height, depth: next.arrayLength))
                    return EffectLibrary.pass("ocean_foam", textures: [next, field.waves, last == nil ? nil : held], buffers: [.value(record)], grid: grid)
                }
                try EffectLibrary.encode(transforms + [foam].compactMap(\.self), into: &graph, label: "Effects.Ocean.waves")
            })
        return (field.waves, field.foam.map { pair in graph.exchange(pair, steps: 0).held })
    }

    public func encode(
        to output: any MTLTexture, at time: Double, session: ComputeEffectSession, into graph: inout PassGraph, sky: ClearSky? = nil, context: EffectContext = .idle
    ) throws(RenderingError) {
        let (maps, spread) = try waves(at: time, session: session, into: &graph)
        let sky = try sky.map { sky throws(RenderingError) in try sky.radiance(session: session, into: &graph) }
        let absorption = [waterAbsorption.x, waterAbsorption.y, waterAbsorption.z]
        let controls = [observer.x, observer.y, observer.z, sun.x, sun.y, sun.z, sunlight, foam, waterRoughness, refractiveIndex, breakingCompression.lowerBound, breakingCompression.upperBound]
        try RenderingError.require(
            controls.allSatisfy(\.isFinite) && refractiveIndex >= 1 && absorption.allSatisfy { $0.isFinite && $0 >= 0 } && (0...Double.pi / 2).contains(horizonSoftness.radians)
                && breakingCompression.lowerBound < breakingCompression.upperBound, .parameters)
        let water = context.resolveLinearSRGB(waterColor)
        let spray = context.resolveLinearSRGB(foamColor)
        let encoding = context.destination.stored(in: output.pixelFormat).displayEncoding
        let parameters = OceanSurfaceUniforms(
            camera: camera.record, sizes: sea.sizes, observer: SIMD3(observer.x, observer.y, max(observer.z, 0.01)), sun: sun, water: SIMD3(water.x, water.y, water.z),
            foam: SIMD3(spray.x, spray.y, spray.z), absorption: waterAbsorption, breaking: SIMD2(breakingCompression.lowerBound, breakingCompression.upperBound), sunlight: max(sunlight, 0),
            foamCoverage: min(max(foam, 0), 1), roughness: min(max(waterRoughness, 0.015), 1), refractiveIndex: refractiveIndex, depth: max(sea.depth, 0.01),
            horizon: Float(sin(horizonSoftness.radians)), encoding: encoding)
        let function = sky == nil ? "render_ocean" : "render_ocean_with_sky"
        let buffers = [Pass.Argument.value(parameters)] + (sky.map { sky in [.value(sky.air)] } ?? [])
        let pass = EffectLibrary.pass(function, textures: [output, maps, sky?.scattering, spread, sky?.optics.depth], buffers: buffers)
        try EffectLibrary.encode([pass], into: &graph)
    }
}
