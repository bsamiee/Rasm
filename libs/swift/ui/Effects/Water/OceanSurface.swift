public import EffectsLayout
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
internal import SimulationLayout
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
        let raised = Mutex<Double?>(nil)

        init(spectrum: any MTLTexture, waves: any MTLTexture) {
            self.spectrum = PreparedTextures([spectrum])
            self.waves = waves
        }
    }

    public var sea: SeaState
    public var sun: SIMD3<Float>
    public var choppiness: Float = 0.85
    public var foam: Float = 0.52
    public var waterRoughness: Float = 0.05
    public var waterColor: Color = Color(red: 0.015, green: 0.16, blue: 0.19)
    public var foamColor: Color = .white
    public var bedColor: Color = Color(.sRGBLinear, red: 0.32, green: 0.28, blue: 0.2)
    public var foamScale: Float = 0.35
    public var foamRelief: Float = 0.02
    public var scatteringAsymmetry: Float = 0.8
    public var camera: BackgroundCamera = .init(direction: SIMD3(0, -0.22, 1))
    public var observer: SIMD3<Float> = SIMD3(0, 0, 3)
    public var sunlight: Float = 4
    public var foamHalfLife: Float = 0
    public var breakingCompression: ClosedRange<Float> = 0.26...0.92
    public var foamDrift: SIMD2<Float> = .zero
    public var refractiveIndex: Float = 1.333
    public var waterAbsorption: SIMD3<Float> = .zero
    public var horizonSoftness: Angle = .radians(0.025)
    public var clock: SimulationClock = .init()

    private var isValid: Bool {
        let reals = [sea.wind.x, sea.wind.y, sea.fetch, sea.depth, sea.peakEnhancement, sea.directionalSpread, sea.sizes.z, sea.minimumWindSpeed, choppiness, foamHalfLife, foamDrift.x, foamDrift.y]
        let isSized =
            (ocean_motion.radix...ocean_motion.longestSide).contains(sea.resolution) && sea.resolution.nonzeroBitCount == 1 && sea.sizes.x > 0 && sea.sizes.x < sea.sizes.y && sea.sizes.y < sea.sizes.z
        let isWindy = sea.minimumWindSpeed > 0 && sea.peakEnhancement >= 1 && sea.directionalSpread >= 0 && (0...1).contains(sea.isotropicShare)
        return reals.allSatisfy(\.isFinite) && isSized && isWindy && sea.fetch > 0 && sea.depth > 0 && choppiness >= 0 && foamHalfLife >= 0
    }

    private func field(session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError) -> Field {
        let side = sea.resolution
        let bands = shader_ocean_surface.bandCount
        let maps = shader_ocean_surface.mapCount
        let field = try session.resources(of: Self.self, for: sea, in: graph) { allocator throws(RenderingError) in
            try Field(
                spectrum: allocator.texture(width: side, height: side, pixelFormat: .rgba32Float, label: "Ocean spectrum", slices: bands),
                waves: allocator.texture(width: side, height: side, pixelFormat: .rgba16Float, label: "Ocean wave maps", slices: maps))
        }
        let parameters = ocean_sea(
            sizes: .init(x: sea.sizes.x, y: sea.sizes.y, z: sea.sizes.z), wind: sea.wind, fetch: sea.fetch, depth: sea.depth, minimum_wind_speed: sea.minimumWindSpeed,
            peak_enhancement: sea.peakEnhancement, directional_spread: sea.directionalSpread, isotropic_share: sea.isotropicShare, seed: sea.seed)
        let grid = Pass.Grid.threads(MTLSize(width: side, height: side, depth: bands))
        try field.spectrum.fill(in: &graph, label: "Effects.Ocean.spectrum", [EffectLibrary.pass("ocean_spectrum", textures: field.spectrum.textures, buffers: [.value(parameters)], grid: grid)])
        return field
    }

    private func raise(_ field: Field, at time: Double, into graph: inout PassGraph) throws(RenderingError) {
        let seconds = Float(time)
        let butterflies = sea.resolution / ocean_motion.radix
        let group = MTLSize(width: butterflies, height: min(sea.resolution, max(1, 32 / butterflies)), depth: 1)
        let lines = Pass.Grid.threads(MTLSize(width: butterflies, height: sea.resolution, depth: field.waves.arrayLength), threadsPerThreadgroup: group)
        let motion = ocean_motion(
            sizes: .init(x: sea.sizes.x, y: sea.sizes.y, z: sea.sizes.z), time: SIMD2(seconds, Float(time - Double(seconds))), choppiness: choppiness)
        func transform(_ kernel: String, _ textures: [any MTLTexture], _ buffers: [Pass.Argument] = []) -> Pass {
            let scratch = 2 * sea.resolution * group.height * MemoryLayout<SIMD4<Float>>.stride
            let bindings = Pass.bindings(textures, buffers: buffers).merging([.threadgroupMemory(0): .threadgroupMemory(scratch)]) { _, length in length }
            return Pass(kernel, bindings: bindings, library: .bundle(EffectLibrary.bundle), constants: [Int(ocean_constant_side.rawValue): .uint32(UInt32(sea.resolution))], grid: lines)
        }
        switch graph.isPrepared(field.waves) && field.raised.withLock({ raised in raised }) == time {
        case true: ()
        case false:
            let transforms = [transform("ocean_rows", [field.waves] + field.spectrum.textures, [.value(motion)]), transform("ocean_columns", [field.waves])]
            try EffectLibrary.encode(transforms, into: &graph, label: "Effects.Ocean.waves")
            field.raised.withLock { raised in raised = time }
            graph.onSubmission(of: field.waves) { withExtendedLifetime(field) {} }
        }
    }

    private func evolved(at time: Double, session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError) -> (field: Field, foam: (any MTLTexture)?) {
        try RenderingError.require(isValid && Float(time).isFinite && breakingCompression.lowerBound < breakingCompression.upperBound, .parameters)
        let field = try field(session: session, into: &graph)
        let foam: (state: [any MTLTexture], last: SimulationStep, share: Double)? =
            try foamHalfLife > 0
            ? session.evolve(
                SeaState.self, for: sea, clock: clock, to: time, into: &graph,
                make: { allocator throws(RenderingError) in
                    try (0..<2).map { _ throws(RenderingError) in
                        try allocator.texture(width: sea.resolution, height: sea.resolution, pixelFormat: .r16Float, label: "Ocean foam", slices: shader_ocean_surface.bandCount)
                    }
                },
                step: { foam, step, graph throws(RenderingError) in
                    try raise(field, at: step.time, into: &graph)
                    let (before, after) = step.states(in: foam)
                    let crests = ocean_crests(
                        sizes: .init(x: sea.sizes.x, y: sea.sizes.y, z: sea.sizes.z), displacement: SIMD2<Float>(SIMD2<Double>(foamDrift) * step.seconds),
                        breaking: SIMD2(breakingCompression.lowerBound, breakingCompression.upperBound), retention: Float(exp2(-step.seconds / Double(foamHalfLife))))
                    let grid = Pass.Grid.threads(MTLSize(width: after.width, height: after.height, depth: after.arrayLength))
                    let spread = EffectLibrary.pass("ocean_foam", textures: [after, field.waves, step.index == 0 ? nil : before], buffers: [.value(crests)], grid: grid)
                    try EffectLibrary.encode([spread], into: &graph, label: "Effects.Ocean.foam")
                }) : nil
        try raise(field, at: time, into: &graph)
        return (field, foam.map { foam in foam.share > 0 ? foam.last.states(in: foam.state).after : foam.last.states(in: foam.state).before })
    }

    @discardableResult public func waves(at time: Double, session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError) -> (maps: any MTLTexture, foam: (any MTLTexture)?) {
        let (field, spread) = try evolved(at: time, session: session, into: &graph)
        return (field.waves, spread)
    }

    public func encode(
        to output: any MTLTexture, at time: Double, session: ComputeEffectSession, into graph: inout PassGraph, sky: ClearSky? = nil,
        clouds: (shading: any MTLTexture, record: metal_cloud_layer)? = nil, context: EffectContext = .idle
    ) throws(RenderingError) {
        let (field, spread) = try evolved(at: time, session: session, into: &graph)
        let sky = try sky.map { sky throws(RenderingError) in try sky.radiance(session: session, into: &graph) }
        let absorption = [waterAbsorption.x, waterAbsorption.y, waterAbsorption.z]
        let controls = [observer.x, observer.y, observer.z, sun.x, sun.y, sun.z, sunlight, foam, waterRoughness, refractiveIndex, breakingCompression.lowerBound, breakingCompression.upperBound]
        try RenderingError.require(
            controls.allSatisfy(\.isFinite) && refractiveIndex >= 1 && absorption.allSatisfy { $0.isFinite && $0 >= 0 } && (0...Double.pi / 2).contains(horizonSoftness.radians)
                && breakingCompression.lowerBound < breakingCompression.upperBound, .parameters)
        let water = context.resolveLinearSRGB(waterColor)
        let spray = context.resolveLinearSRGB(foamColor)
        let ground = context.resolveLinearSRGB(bedColor)
        let encoding = context.destination.stored(in: output.pixelFormat).displayEncoding
        let parameters = shader_ocean_surface(
            camera: camera.parameters(width: output.width, height: output.height), sizes: sea.sizes,
            observer: SIMD3(observer.x, observer.y, Float(signOf: observer.z, magnitudeOf: max(abs(observer.z), 0.01))), sun: sun, water: SIMD3(water.x, water.y, water.z),
            bed: SIMD3(ground.x, ground.y, ground.z), foam: SIMD3(spray.x, spray.y, spray.z), absorption: waterAbsorption,
            breaking: SIMD2(breakingCompression.lowerBound, breakingCompression.upperBound), sunlight: max(sunlight, 0), foam_coverage: min(max(foam, 0), 1),
            roughness: min(max(waterRoughness, 0.015), 1), refractive_index: refractiveIndex, depth: sea.depth, horizon: Float(sin(horizonSoftness.radians)),
            asymmetry: min(max(scatteringAsymmetry, -0.99), 0.99), foam_scale: max(foamScale, 0.001), foam_relief: max(foamRelief, 0), encoding: encoding)
        let function = sky == nil ? "render_ocean" : "render_ocean_with_sky"
        let buffers = [Pass.Argument.value(parameters)] + (sky.map { sky in [.value(sky.air), .value(clouds?.record ?? metal_cloud_layer())] } ?? [])
        let textures = [output, field.waves, sky?.scattering, spread, sky?.optics.depth] + field.spectrum.textures + [clouds?.shading]
        let pass = EffectLibrary.pass(function, textures: textures, buffers: buffers)
        try EffectLibrary.encode([pass], into: &graph)
    }
}
