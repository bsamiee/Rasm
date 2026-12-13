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
        fileprivate let even: any MTLTexture
        fileprivate let odd: any MTLTexture

        public var waveMaps: any MTLTexture { even }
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

    public func prepare(into graph: inout PassGraph) throws(MetalPipelineError) -> Spectrum {
        let texture = try texture(layers: 3, on: graph.commandQueue.device, label: "Ocean spectrum")
        let parameters = VisualShaderParameters([
            SIMD4(sea.sizes, 0.5 * Float(sea.resolution)), SIMD4(sea.wind.x, sea.wind.y, max(sea.fetch, 1), max(sea.depth, 0.01)),
            SIMD4(Float(UInt16(truncatingIfNeeded: sea.seed)), Float(sea.seed >> 16), 0, 0)
        ])
        try parameters.encode("seed_ocean_spectrum", output: texture, into: &graph, depth: 3)
        return Spectrum(sea: sea, coefficients: texture)
    }

    public func makeWorkspace(on device: any MTLDevice) throws(MetalPipelineError) -> Workspace {
        let even = try texture(layers: 9, on: device, label: "Ocean wave maps")
        let odd = try texture(layers: 9, on: device, label: "Ocean Fourier scratch")
        return Workspace(even: even, odd: odd)
    }

    public func evolve(_ spectrum: Spectrum, in workspace: Workspace, at time: Double, into graph: inout PassGraph) throws(MetalPipelineError) {
        try PassGraph.require(
            spectrum.sea == sea && workspace.even.width == sea.resolution, subject: "OceanSurface", message: "Preparing the new sea state and matching transform workspace is required")
        let parameters = VisualShaderParameters([SIMD4(sea.sizes, 0), SIMD4(max(sea.depth, 0.01), Float(time), max(choppiness, 0), 0)])
        try parameters.encode("evolve_ocean_spectrum", output: workspace.even, into: &graph, inputs: [spectrum.coefficients], depth: 9)
        let count = sea.resolution.trailingZeroBitCount
        _ = try (0..<(2 * count)).map { pass throws(MetalPipelineError) in
            let (input, output) = pass.isMultiple(of: 2) ? (workspace.even, workspace.odd) : (workspace.odd, workspace.even)
            let (axis, stage) = pass.quotientAndRemainder(dividingBy: count)
            try VisualShaderParameters([SIMD4(Float(axis), Float(stage), 0, 0)]).encode("inverse_ocean_transform", output: output, into: &graph, inputs: [input], depth: 9)
        }
    }

    public func encode(_ workspace: Workspace, to output: any MTLTexture, into graph: inout PassGraph, sky: ClearSky.Lookup? = nil, context: EffectContext = .idle) throws(MetalPipelineError) {
        let parameters = VisualShaderParameters([
            SIMD4(sea.sizes, min(max(waterRoughness, 0.015), 1)), SIMD4(observer.x, observer.y, max(observer.z, 0.01), min(max(foam, 0), 1)), SIMD4(sun, max(sunlight, 0)), camera.parameters,
            context.resolveRGBA(waterColor), context.resolveRGBA(foamColor)
        ])
        let function = sky == nil ? "render_ocean" : "render_ocean_with_sky"
        try parameters.encode(function, output: output, into: &graph, inputs: [workspace.waveMaps] + [sky?.scattering].compactMap(\.self))
    }

    private func texture(layers: Int, on device: any MTLDevice, label: String) throws(MetalPipelineError) -> any MTLTexture {
        let n = sea.resolution
        let valid = (16...1024).contains(n) && n.nonzeroBitCount == 1 && sea.sizes.x > 0 && sea.sizes.x < sea.sizes.y && sea.sizes.y < sea.sizes.z && sea.sizes.z.isFinite
        try PassGraph.require(valid, subject: "OceanSurface", message: "Ocean grids need a power-of-two resolution in 16...1024 and three ascending tile sizes")
        let descriptor = MTLTextureDescriptor()
        descriptor.textureType = .type2DArray
        descriptor.pixelFormat = device.supports32BitFloatFiltering ? .rgba32Float : .rgba16Float
        descriptor.width = n
        descriptor.height = n
        descriptor.arrayLength = layers
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .shaderWrite]
        let texture =
            switch device.makeTexture(descriptor: descriptor) {
            case let texture?: texture
            case nil: throw MetalPipelineError(subject: "OceanSurface", reason: .resourceCreationFailed(label))
            }
        texture.label = label
        return texture
    }
}
