internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct OceanSurface: Equatable, Sendable {
    public struct SeaState: Equatable, Sendable {
        public var wind: SIMD2<Float>
        public var fetch: Float
        public var depth: Float
        public var sizes: SIMD3<Float>
        public var resolution: Int
        public var seed: UInt32

        public init(wind: SIMD2<Float>, fetch: Float, depth: Float, sizes: SIMD3<Float> = SIMD3(28, 99, 361), resolution: Int = 128, seed: UInt32 = 0) {
            self.wind = wind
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
    }

    public var sea: SeaState
    public var choppiness: Float
    public var foam: Float
    public var waterRoughness: Float
    public var waterColor: Color
    public var foamColor: Color
    public var camera: BackgroundCamera
    public var observer: SIMD3<Float>
    public var sun: SIMD3<Float>
    public var sunlight: Float

    public init(
        sea: SeaState, sun: SIMD3<Float>, choppiness: Float = 0.85, foam: Float = 0.52, waterRoughness: Float = 0.05, waterColor: Color = Color(red: 0.015, green: 0.16, blue: 0.19),
        foamColor: Color = .white, camera: BackgroundCamera = .init(direction: SIMD3(0, -0.22, 1)), observer: SIMD3<Float> = SIMD3(0, 0, 3), sunlight: Float = 4
    ) {
        self.sea = sea
        self.choppiness = choppiness
        self.foam = foam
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
            SIMD4(Float(UInt16(truncatingIfNeeded: sea.seed)), Float(sea.seed >> 16), 0, 0)
        ])
        let coefficients = Pass.Grid.threads(MTLSize(width: texture.width, height: texture.height, depth: texture.arrayLength))
        try EffectLibrary.encode([EffectLibrary.pass("seed_ocean_spectrum", textures: [texture], buffers: [parameters], grid: coefficients)], into: &graph)
        return Spectrum(sea: sea, coefficients: texture)
    }

    public func makeWorkspace(on device: any MTLDevice) throws(RenderingError) -> Workspace {
        try Workspace(waveMaps: texture(layers: 6, on: device, label: "Ocean wave maps"), rows: texture(layers: 6, on: device, label: "Ocean Fourier rows"))
    }

    public func evolve(_ spectrum: Spectrum, in workspace: Workspace, at time: Double, into graph: inout PassGraph) throws(RenderingError) {
        try RenderingError.require(spectrum.sea == sea && workspace.waveMaps.width == sea.resolution, .parameters)
        let butterflies = sea.resolution / 16
        let group = MTLSize(width: butterflies, height: min(sea.resolution, max(1, 32 / butterflies)), depth: 1)
        let lines = Pass.Grid.threads(MTLSize(width: butterflies, height: sea.resolution, depth: 6), threadsPerThreadgroup: group)
        let rows = EffectLibrary.pass(
            "evolve_ocean_rows_\(sea.resolution)", textures: [workspace.rows, spectrum.coefficients],
            buffers: [.array([SIMD4(sea.sizes, 0), SIMD4(max(sea.depth, 0.01), Float(time), max(choppiness, 0), 0)])], grid: lines)
        let columns = EffectLibrary.pass("transform_ocean_columns_\(sea.resolution)", textures: [workspace.waveMaps, workspace.rows], grid: lines)
        try EffectLibrary.encode([rows, columns], into: &graph)
    }

    public func encode(_ workspace: Workspace, to output: any MTLTexture, into graph: inout PassGraph, sky: ClearSky.Lookup? = nil, context: EffectContext = .idle) throws(RenderingError) {
        try output.validateWrite(inputs: [sky?.scattering].compactMap(\.self), device: graph.commandQueue.device, matchingSize: false)
        try RenderingError.require(workspace.waveMaps.device === output.device, .sameDevice)
        let parameters = Pass.Argument.array([
            SIMD4(sea.sizes, min(max(waterRoughness, 0.015), 1)), SIMD4(observer.x, observer.y, max(observer.z, 0.01), min(max(foam, 0), 1)), SIMD4(sun, max(sunlight, 0)),
            SIMD4(camera.record.direction, camera.record.spread), context.resolveRGBA(waterColor), context.resolveRGBA(foamColor)
        ])
        let function = sky == nil ? "render_ocean" : "render_ocean_with_sky"
        let pass = EffectLibrary.pass(function, textures: [output, workspace.waveMaps] + [sky?.scattering].compactMap(\.self), buffers: [parameters])
        try EffectLibrary.encode([pass], into: &graph)
    }

    private func texture(layers: Int, on device: any MTLDevice, label: String) throws(RenderingError) -> any MTLTexture {
        let n = sea.resolution
        let valid = (16...1024).contains(n) && n.nonzeroBitCount == 1 && sea.sizes.x > 0 && sea.sizes.x < sea.sizes.y && sea.sizes.y < sea.sizes.z && sea.sizes.z.isFinite
        try RenderingError.require(valid, .parameters)
        let descriptor = MTLTextureDescriptor()
        descriptor.textureType = .type2DArray
        descriptor.pixelFormat = .rgba16Float
        descriptor.width = n
        descriptor.height = n
        descriptor.arrayLength = layers
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .shaderWrite]
        let texture =
            switch device.makeTexture(descriptor: descriptor) {
            case let texture?: texture
            case nil: throw RenderingError(.unavailable(.texture(width: n, height: n)))
            }
        texture.label = label
        return texture
    }
}
