internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct OceanSurface: Equatable, Sendable {
    public struct SeaState: Equatable, Sendable {
        public var wind: SIMD2<Float>
        public var minimumWindSpeed: Float
        public var fetch: Float
        public var depth: Float
        public var sizes: SIMD3<Float>
        public var resolution: Int
        public var seed: UInt32

        public init(wind: SIMD2<Float>, fetch: Float, depth: Float, sizes: SIMD3<Float> = SIMD3(28, 99, 361), resolution: Int = 128, seed: UInt32 = 0, minimumWindSpeed: Float = 0.3) {
            self.wind = wind
            self.minimumWindSpeed = minimumWindSpeed
            self.fetch = fetch
            self.depth = depth
            self.sizes = sizes
            self.resolution = resolution
            self.seed = seed
        }
    }

    public struct Spectrum: Sendable {
        fileprivate let sea: SeaState
        fileprivate let coefficients: any MTLTexture
    }

    public struct Workspace: Sendable {
        public let waveMaps: any MTLTexture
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
    public var waterColor: Color
    public var foamColor: Color
    public var camera: BackgroundCamera
    public var observer: SIMD3<Float>
    public var sun: SIMD3<Float>
    public var sunlight: Float

    public init(
        sea: SeaState, sun: SIMD3<Float>, choppiness: Float = 0.85, foam: Float = 0.52, waterRoughness: Float = 0.05, waterColor: Color = Color(red: 0.015, green: 0.16, blue: 0.19),
        foamColor: Color = .white, camera: BackgroundCamera = .init(direction: SIMD3(0, -0.22, 1)), observer: SIMD3<Float> = SIMD3(0, 0, 3), sunlight: Float = 4,
        foamHalfLife: Float = 0, breakingCompression: ClosedRange<Float> = 0.26...0.92, foamDrift: SIMD2<Float> = .zero
    ) {
        self.sea = sea
        self.choppiness = choppiness
        self.foam = foam
        self.foamHalfLife = foamHalfLife
        self.breakingCompression = breakingCompression
        self.foamDrift = foamDrift
        self.waterRoughness = waterRoughness
        self.waterColor = waterColor
        self.foamColor = foamColor
        self.camera = camera
        self.observer = observer
        self.sun = sun
        self.sunlight = sunlight
    }

    public func prepare(into graph: inout PassGraph) throws(RenderingError) -> Spectrum {
        let texture = try texture(layers: 3, on: graph.commandQueue.device, label: "Ocean spectrum")
        let parameters = Pass.Argument.array([
            SIMD4(sea.sizes, 0.5 * Float(sea.resolution)), SIMD4(sea.wind.x, sea.wind.y, max(sea.fetch, 1), max(sea.depth, 0.01)),
            SIMD4(Float(UInt16(truncatingIfNeeded: sea.seed)), Float(sea.seed >> 16), sea.minimumWindSpeed, 0)
        ])
        let coefficients = Pass.Grid.threads(MTLSize(width: texture.width, height: texture.height, depth: texture.arrayLength))
        try EffectLibrary.encode([EffectLibrary.pass("seed_ocean_spectrum", textures: [texture], buffers: [parameters], grid: coefficients)], into: &graph)
        return Spectrum(sea: sea, coefficients: texture)
    }

    public func makeWorkspace(on device: any MTLDevice) throws(RenderingError) -> Workspace {
        let count = foamHalfLife > 0 ? 2 : 0
        let foam = try (0..<count).map { index throws(RenderingError) in try texture(layers: 3, on: device, label: "Ocean foam \(index)", format: .r16Float) }
        return try Workspace(waveMaps: texture(layers: 6, on: device, label: "Ocean wave maps"), rows: texture(layers: 6, on: device, label: "Ocean Fourier rows"), foamMaps: foam)
    }

    @discardableResult
    public func evolve(
        _ spectrum: Spectrum, in workspace: Workspace, at time: Double, into graph: inout PassGraph, history: (texture: any MTLTexture, time: Double)? = nil
    ) throws(RenderingError) -> (any MTLTexture)? {
        try RenderingError.require(spectrum.sea == sea && workspace.waveMaps.width == sea.resolution && Float(time).isFinite, .parameters)
        try RenderingError.require([workspace.waveMaps, spectrum.coefficients].allSatisfy { graph.commandQueue.device === $0.device }, .sameDevice)
        try RenderingError.require(
            foamHalfLife.isFinite && foamHalfLife >= 0 && breakingCompression.lowerBound.isFinite && breakingCompression.upperBound.isFinite
                && breakingCompression.lowerBound < breakingCompression.upperBound && foamDrift.x.isFinite && foamDrift.y.isFinite, .parameters)
        try RenderingError.require(history.map { previous in
            previous.time.isFinite && previous.time <= time && foamHalfLife > 0 && workspace.foamMaps.contains { $0 === previous.texture }
        } ?? true, .parameters)
        let nextFoam = foamHalfLife > 0 ? workspace.foamMaps.first { $0 !== history?.texture } : nil
        try RenderingError.require(foamHalfLife == 0 || nextFoam != nil, .parameters)
        let butterflies = sea.resolution / 16
        let group = MTLSize(width: butterflies, height: min(sea.resolution, max(1, 32 / butterflies)), depth: 1)
        let lines = Pass.Grid.threads(MTLSize(width: butterflies, height: sea.resolution, depth: 6), threadsPerThreadgroup: group)
        let rows = EffectLibrary.pass(
            "evolve_ocean_rows_\(sea.resolution)", textures: [workspace.rows, spectrum.coefficients],
            buffers: [.array([SIMD4(sea.sizes, 0), SIMD4(max(sea.depth, 0.01), Float(time), max(choppiness, 0), 0)])], grid: lines)
        let columns = EffectLibrary.pass("transform_ocean_columns_\(sea.resolution)", textures: [workspace.waveMaps, workspace.rows], grid: lines)
        let persistence = nextFoam.map { texture in
            let elapsed = history.map { Float(time - $0.time) } ?? 0
            let frame = SIMD4(foamDrift.x * elapsed, foamDrift.y * elapsed, exp2(-elapsed / foamHalfLife), 0)
            let grid = Pass.Grid.threads(MTLSize(width: texture.width, height: texture.height, depth: texture.arrayLength))
            return EffectLibrary.pass(
                "ocean_foam", textures: [texture, workspace.waveMaps, history?.texture],
                buffers: [.value(SIMD4(sea.sizes, 0)), .value(frame), .value(SIMD2(breakingCompression.lowerBound, breakingCompression.upperBound))], grid: grid)
        }
        try EffectLibrary.encode([rows, columns] + [persistence].compactMap(\.self), into: &graph)
        return nextFoam
    }

    public func encode(
        _ workspace: Workspace, to output: any MTLTexture, into graph: inout PassGraph, sky: ClearSky.Lookup? = nil, context: EffectContext = .idle, persistentFoam: (any MTLTexture)? = nil
    ) throws(RenderingError) {
        try output.validateWrite(inputs: [sky?.scattering].compactMap(\.self), device: graph.commandQueue.device, matchingSize: false)
        try RenderingError.require(workspace.waveMaps.device === output.device, .sameDevice)
        try RenderingError.require(persistentFoam.map { texture in workspace.foamMaps.contains { $0 === texture } } ?? true, .parameters)
        try RenderingError.require(breakingCompression.lowerBound.isFinite && breakingCompression.upperBound.isFinite && breakingCompression.lowerBound < breakingCompression.upperBound, .parameters)
        let view = camera.record
        let parameters = Pass.Argument.array([
            SIMD4(sea.sizes, min(max(waterRoughness, 0.015), 1)), SIMD4(observer.x, observer.y, max(observer.z, 0.01), min(max(foam, 0), 1)), SIMD4(sun, max(sunlight, 0)),
            SIMD4(view.direction, view.spread), context.resolveRGBA(waterColor), context.resolveRGBA(foamColor), SIMD4(breakingCompression.lowerBound, breakingCompression.upperBound, 0, 0)
        ])
        let function = sky == nil ? "render_ocean" : "render_ocean_with_sky"
        let pass = EffectLibrary.pass(function, textures: [output, workspace.waveMaps, sky?.scattering, persistentFoam], buffers: [parameters])
        try EffectLibrary.encode([pass], into: &graph)
    }

    private func texture(layers: Int, on device: any MTLDevice, label: String, format: MTLPixelFormat = .rgba16Float) throws(RenderingError) -> any MTLTexture {
        let n = sea.resolution
        let valid =
            (16...1024).contains(n) && n.nonzeroBitCount == 1 && sea.sizes.x > 0 && sea.sizes.x < sea.sizes.y && sea.sizes.y < sea.sizes.z && sea.sizes.z.isFinite
            && sea.minimumWindSpeed.isFinite && sea.minimumWindSpeed > 0 && [sea.wind.x, sea.wind.y, sea.fetch, sea.depth].allSatisfy(\.isFinite)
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
}
