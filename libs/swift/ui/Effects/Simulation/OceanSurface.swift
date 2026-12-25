internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct OceanSurface: Equatable, Sendable {
    public struct SeaState: Equatable, Sendable {
        public var wind: SIMD2<Float>
        public var minimumWindSpeed: Float
        public var fetch: Float
        public var depth: Float
        public var sizes: SIMD3<Float>
        public var resolution: Int
        public var seed: UInt32
        public var peakEnhancement: Float
        public var directionalSpread: Float
        public var isotropicShare: Float

        public init(
            wind: SIMD2<Float>, fetch: Float, depth: Float, sizes: SIMD3<Float> = SIMD3(28, 99, 361), resolution: Int = 128, seed: UInt32 = 0, minimumWindSpeed: Float = 0.3,
            peakEnhancement: Float = 3.3, directionalSpread: Float = 3, isotropicShare: Float = 0.05
        ) {
            self.wind = wind
            self.minimumWindSpeed = minimumWindSpeed
            self.fetch = fetch
            self.depth = depth
            self.sizes = sizes
            self.resolution = resolution
            self.seed = seed
            self.peakEnhancement = peakEnhancement
            self.directionalSpread = directionalSpread
            self.isotropicShare = isotropicShare
        }
    }

    public struct Spectrum: Sendable {
        fileprivate let sea: SeaState
        fileprivate let coefficients: any MTLTexture
    }

    public struct Workspace: Sendable {
        public let waveMaps: any MTLTexture
        fileprivate let sea: SeaState
        fileprivate let rows: any MTLTexture
        fileprivate let foamMaps: [any MTLTexture]
    }

    public var sea: SeaState
    public var choppiness: Float
    public var foam: Float
    public var foamHalfLife: Float
    public var breakingCompression: ClosedRange<Float>
    public var foamDrift: SIMD2<Float>
    public var waterRoughness: Float
    public var refractiveIndex: Float
    public var waterAbsorption: SIMD3<Float>
    public var horizonSoftness: Angle
    public var waterColor: Color
    public var foamColor: Color
    public var camera: BackgroundCamera
    public var observer: SIMD3<Float>
    public var sun: SIMD3<Float>
    public var sunlight: Float

    public init(
        sea: SeaState, sun: SIMD3<Float>, choppiness: Float = 0.85, foam: Float = 0.52, waterRoughness: Float = 0.05, waterColor: Color = Color(red: 0.015, green: 0.16, blue: 0.19),
        foamColor: Color = .white, camera: BackgroundCamera = .init(direction: SIMD3(0, -0.22, 1)), observer: SIMD3<Float> = SIMD3(0, 0, 3), sunlight: Float = 4, foamHalfLife: Float = 0,
        breakingCompression: ClosedRange<Float> = 0.26...0.92, foamDrift: SIMD2<Float> = .zero, refractiveIndex: Float = 1.333, waterAbsorption: SIMD3<Float> = .zero,
        horizonSoftness: Angle = .radians(0.025)
    ) {
        self.sea = sea
        self.choppiness = choppiness
        self.foam = foam
        self.foamHalfLife = foamHalfLife
        self.breakingCompression = breakingCompression
        self.foamDrift = foamDrift
        self.waterRoughness = waterRoughness
        self.refractiveIndex = refractiveIndex
        self.waterAbsorption = waterAbsorption
        self.horizonSoftness = horizonSoftness
        self.waterColor = waterColor
        self.foamColor = foamColor
        self.camera = camera
        self.observer = observer
        self.sun = sun
        self.sunlight = sunlight
    }

    public func prepare(into graph: inout PassGraph) throws(RenderingError) -> Spectrum {
        let texture = try texture(layers: OceanSeaRecord.bandCount, on: graph.commandQueue.device, label: "Ocean spectrum", format: .rgba32Float)
        let parameters = OceanSeaRecord(
            sizes: .init(x: sea.sizes.x, y: sea.sizes.y, z: sea.sizes.z), wind: .init(x: sea.wind.x, y: sea.wind.y), fetch: max(sea.fetch, 1), depth: max(sea.depth, 0.01), minimumWindSpeed: sea.minimumWindSpeed, peakEnhancement: sea.peakEnhancement,
            directionalSpread: sea.directionalSpread, isotropicShare: sea.isotropicShare, seed: sea.seed)
        let coefficients = Pass.Grid.threads(MTLSize(width: texture.width, height: texture.height, depth: texture.arrayLength))
        try EffectLibrary.encode([EffectLibrary.pass("ocean_spectrum", textures: [texture], buffers: [.value(parameters)], grid: coefficients)], into: &graph)
        return Spectrum(sea: sea, coefficients: texture)
    }

    public func makeWorkspace(on device: any MTLDevice) throws(RenderingError) -> Workspace {
        let bands = OceanSeaRecord.bandCount
        let maps = OceanMotionRecord.mapCount
        let foam = try (0..<(foamHalfLife > 0 ? 2 : 0)).map { index throws(RenderingError) in try texture(layers: bands, on: device, label: "Ocean foam \(index)", format: .r16Float) }
        return try Workspace(waveMaps: texture(layers: maps, on: device, label: "Ocean wave maps"), sea: sea, rows: texture(layers: maps, on: device, label: "Ocean Fourier rows"), foamMaps: foam)
    }

    private func texture(layers: Int, on device: any MTLDevice, label: String, format: MTLPixelFormat = .rgba16Float) throws(RenderingError) -> any MTLTexture {
        let n = sea.resolution
        let valid =
            (OceanMotionRecord.radix...OceanMotionRecord.longestSide).contains(n) && n.nonzeroBitCount == 1 && sea.sizes.x > 0 && sea.sizes.x < sea.sizes.y && sea.sizes.y < sea.sizes.z && sea.sizes.z.isFinite && sea.minimumWindSpeed.isFinite
            && sea.minimumWindSpeed > 0 && [sea.wind.x, sea.wind.y, sea.fetch, sea.depth, sea.peakEnhancement, sea.directionalSpread].allSatisfy(\.isFinite) && sea.peakEnhancement >= 1
            && sea.directionalSpread >= 0 && (0...1).contains(sea.isotropicShare)
        try RenderingError.require(valid, .parameters)
        let descriptor = MTLTextureDescriptor()
        descriptor.textureType = .type2DArray
        descriptor.pixelFormat = format
        descriptor.width = n
        descriptor.height = n
        descriptor.arrayLength = layers
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .shaderWrite]
        return try device.texture(descriptor, label: label)
    }

    @discardableResult public func evolve(
        _ spectrum: Spectrum, in workspace: Workspace, at time: Double, into graph: inout PassGraph, history: (texture: any MTLTexture, time: Double)? = nil
    ) throws(RenderingError) -> (any MTLTexture)? {
        let seconds = Float(time)
        try RenderingError.require(spectrum.sea == sea && workspace.sea == sea && seconds.isFinite && choppiness.isFinite, .parameters)
        try RenderingError.require([workspace.waveMaps, spectrum.coefficients].allSatisfy { graph.commandQueue.device === $0.device }, .sameDevice)
        try RenderingError.require(
            foamHalfLife.isFinite && foamHalfLife >= 0 && breakingCompression.lowerBound.isFinite && breakingCompression.upperBound.isFinite
                && breakingCompression.lowerBound < breakingCompression.upperBound && foamDrift.x.isFinite && foamDrift.y.isFinite, .parameters)
        try RenderingError.require(
            history.map { previous in previous.time.isFinite && previous.time <= time && foamHalfLife > 0 && workspace.foamMaps.contains { $0 === previous.texture } } ?? true, .parameters)
        let nextFoam = foamHalfLife > 0 ? workspace.foamMaps.first { $0 !== history?.texture } : nil
        try RenderingError.require(foamHalfLife == 0 || nextFoam != nil, .parameters)
        let sizes = packed_float3(x: sea.sizes.x, y: sea.sizes.y, z: sea.sizes.z)
        let butterflies = sea.resolution / OceanMotionRecord.radix
        let group = MTLSize(width: butterflies, height: min(sea.resolution, max(1, 32 / butterflies)), depth: 1)
        let lines = Pass.Grid.threads(MTLSize(width: butterflies, height: sea.resolution, depth: workspace.waveMaps.arrayLength), threadsPerThreadgroup: group)
        let motion = OceanMotionRecord(sizes: sizes, time: .init(x: seconds, y: Float(time - Double(seconds))), choppiness: max(choppiness, 0))
        func transform(_ function: String, _ textures: [any MTLTexture], _ buffers: [Pass.Argument] = []) -> Pass {
            let scratch = 2 * sea.resolution * group.height * MemoryLayout<SIMD4<Float>>.stride
            let bindings = Pass.bindings(textures, buffers: buffers).merging([.threadgroupMemory(0): .threadgroupMemory(scratch)]) { _, length in length }
            return Pass(function, bindings: bindings, library: .bundle(EffectLibrary.bundle), constants: [Int(ocean_constant_side.rawValue): .uint32(UInt32(sea.resolution))], grid: lines)
        }
        let rows = transform("ocean_rows", [workspace.rows, spectrum.coefficients], [.value(motion)])
        let columns = transform("ocean_columns", [workspace.waveMaps, workspace.rows])
        let persistence = nextFoam.map { texture in
            let elapsed = history.map { time - $0.time } ?? 0
            let retention = Float(exp2(-elapsed / Double(foamHalfLife)))
            let travel = retention > 0 ? SIMD2<Float>(SIMD2<Double>(foamDrift) * elapsed) : .zero
            let frame = OceanCrestsRecord(
                sizes: sizes, displacement: .init(x: travel.x, y: travel.y), breaking: .init(x: breakingCompression.lowerBound, y: breakingCompression.upperBound), retention: retention)
            let grid = Pass.Grid.threads(MTLSize(width: texture.width, height: texture.height, depth: texture.arrayLength))
            return EffectLibrary.pass("ocean_foam", textures: [texture, workspace.waveMaps, history?.texture], buffers: [.value(frame)], grid: grid)
        }
        try EffectLibrary.encode([rows, columns] + [persistence].compactMap(\.self), into: &graph)
        return nextFoam
    }

    public func encode(
        _ workspace: Workspace, of spectrum: Spectrum, to output: any MTLTexture, into graph: inout PassGraph, sky: ClearSky.Lookup? = nil, context: EffectContext = .idle, persistentFoam: (any MTLTexture)? = nil
    ) throws(RenderingError) {
        try output.validateWrite(inputs: [sky?.scattering, sky?.optics.depth].compactMap(\.self), device: graph.commandQueue.device, matchingSize: false)
        try RenderingError.require(workspace.waveMaps.device === output.device, .sameDevice)
        try RenderingError.require(persistentFoam.map { texture in workspace.foamMaps.contains { $0 === texture } } ?? true, .parameters)
        let absorption = [waterAbsorption.x, waterAbsorption.y, waterAbsorption.z]
        let controls = [observer.x, observer.y, observer.z, sun.x, sun.y, sun.z, sunlight, foam, waterRoughness, refractiveIndex, breakingCompression.lowerBound, breakingCompression.upperBound]
        try RenderingError.require(
            workspace.sea == sea && spectrum.sea == sea && controls.allSatisfy(\.isFinite) && refractiveIndex >= 1 && absorption.allSatisfy { $0.isFinite && $0 >= 0 } && (0...Double.pi / 2).contains(horizonSoftness.radians)
                && breakingCompression.lowerBound < breakingCompression.upperBound, .parameters)
        let water = context.resolveLinearSRGB(waterColor)
        let spray = context.resolveLinearSRGB(foamColor)
        let encoding = context.destination.stored(in: output.pixelFormat).displayEncoding
        let parameters = OceanSurfaceRecord(
            camera: camera.record, sizes: sea.sizes, observer: SIMD3(observer.x, observer.y, max(observer.z, 0.01)), sun: sun, water: SIMD3(water.x, water.y, water.z),
            foam: SIMD3(spray.x, spray.y, spray.z), absorption: waterAbsorption, breaking: SIMD2(breakingCompression.lowerBound, breakingCompression.upperBound), sunlight: max(sunlight, 0),
            foamCoverage: min(max(foam, 0), 1), roughness: min(max(waterRoughness, 0.015), 1), refractiveIndex: refractiveIndex, depth: max(sea.depth, 0.01),
            horizon: Float(sin(horizonSoftness.radians)), encoding: encoding)
        let function = sky == nil ? "render_ocean" : "render_ocean_with_sky"
        let buffers = [Pass.Argument.value(parameters)] + (sky.map { [.value($0.record)] } ?? [])
        let pass = EffectLibrary.pass(function, textures: [output, workspace.waveMaps, sky?.scattering, persistentFoam, sky?.optics.depth, spectrum.coefficients], buffers: buffers)
        try EffectLibrary.encode([pass], into: &graph)
    }
}
