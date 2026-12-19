internal import Algorithms
internal import EffectsLayout
internal import Foundation
@unsafe @preconcurrency public import Metal
public import Rendering
public import simd

// --- [SERVICES] ------------------------------------------------------------------------

public struct GroundCover: Sendable {
    public struct Gusts: Equatable, Sendable {
        public var wavelength: Float?
        public var advection: SIMD2<Float>?
        public var evolution: Float

        public init(wavelength: Float? = nil, advection: SIMD2<Float>? = nil, evolution: Float = 0) {
            self.wavelength = wavelength
            self.advection = advection
            self.evolution = evolution
        }
    }

    public struct Species: Equatable, Sendable {
        public let height: ClosedRange<Float>
        public let halfWidth: Float
        public let flexibility: Float
        public let color: SIMD3<Float>
        public let weight: Float
        public let rootColor: SIMD3<Float>?
        public let tipColor: SIMD3<Float>?

        public init(height: ClosedRange<Float>, halfWidth: Float, flexibility: Float, color: SIMD3<Float>, weight: Float = 1, rootColor: SIMD3<Float>? = nil, tipColor: SIMD3<Float>? = nil) {
            self.height = height
            self.halfWidth = halfWidth
            self.flexibility = flexibility
            self.color = color
            self.weight = weight
            self.rootColor = rootColor
            self.tipColor = tipColor
        }
    }

    private let pipeline: any MTLRenderPipelineState
    private let depthState: any MTLDepthStencilState
    private let pixelFormat: MTLPixelFormat
    private let sampleCount: Int

    // --- [PIPELINE]

    public init(device: any MTLDevice, pixelFormat: MTLPixelFormat, sampleCount: Int = 1, depthCompare: MTLCompareFunction = .lessEqual) throws(RenderingError) {
        try RenderingError.require(device.supportsFamily(.apple7), .deviceFamily(.apple7))
        try RenderingError.require(pixelFormat != .invalid, .pixelFormat(pixelFormat))
        try RenderingError.require(sampleCount > 0 && device.supportsTextureSampleCount(sampleCount), .sampleCount(sampleCount))
        let library = try PipelineLibrary.loadEffectsLibrary(device: device, bundle: EffectLibrary.bundle)
        let mesh = MTL4LibraryFunctionDescriptor()
        mesh.library = library
        mesh.name = "ground_cover"
        let fragment = MTL4LibraryFunctionDescriptor()
        fragment.library = library
        fragment.name = "ground_cover_ink"
        let descriptor = MTL4MeshRenderPipelineDescriptor()
        descriptor.options = MTL4PipelineOptions(reflection: [])
        descriptor.meshFunctionDescriptor = mesh
        descriptor.fragmentFunctionDescriptor = fragment
        descriptor.colorAttachments[0]?.pixelFormat = pixelFormat
        descriptor.rasterSampleCount = sampleCount
        let depth = MTLDepthStencilDescriptor()
        depth.depthCompareFunction = depthCompare
        depth.isDepthWriteEnabled = true
        let depthState = device.makeDepthStencilState(descriptor: depth)
        self.pixelFormat = pixelFormat
        self.sampleCount = sampleCount
        self.depthState =
            switch depthState {
            case let depthState?: depthState
            case nil: throw .init(.unavailable(.depthStencilState))
            }
        let mapError: (NSError) -> RenderingError.Reason = { error in .pipelineCompilationFailed(mesh.name ?? "ground_cover", error) }
        let pipeline = try RenderingError.bridging(as: mapError) {
            try device.makeCompiler(descriptor: MTL4CompilerDescriptor()).makeRenderPipelineState(descriptor: descriptor, compilerTaskOptions: nil)
        }
        self.pipeline = pipeline
    }

    // --- [ENCODING]

    public func encode(
        terrain: any MTLTexture, density: any MTLTexture, destination: any MTLTexture, depth: any MTLTexture, species: [Species], patches: SIMD2<UInt32>, worldBoundsXZ: SIMD4<Float>,
        clipFromWorld: simd_float4x4, camera: SIMD3<Float>, lodDistance: Float, wind: SIMD3<Float>, time: Float, into graph: inout PassGraph, bladesPerPatch: Int? = nil, seed: UInt32 = 0,
        cover: Coverage = .whole, clumpSize: Float = 0.4, swayFloor: Float = 0.4, farThinning: Float = 0.875, gusts: Gusts = Gusts(), terrainAlignment: Float = 0, clustering: Float = 1,
        taper: SIMD2<Float> = SIMD2(0.76, 0.4), distantWidth: Float = 2.2
    ) throws(RenderingError) {
        let targets: [any MTLTexture] = [destination, depth]
        let inputs: [any MTLTexture] = [terrain, density]
        let device = pipeline.device
        try RenderingError.require(graph.commandQueue.device === device && (targets + inputs).allSatisfy { texture in texture.device === device }, .sameDevice)
        switch targets.first(where: { $0.sampleCount != sampleCount }) {
        case let mismatched?: throw .init(.unmet(.sampleCount(mismatched.sampleCount)))
        case nil: ()
        }
        switch targets.first(where: { !$0.usage.contains(.renderTarget) }) {
        case let invalid?: throw .init(.unmet(.textureUsage(invalid.usage)))
        case nil: ()
        }
        switch inputs.first(where: { $0.textureType != .type2D }) {
        case let invalid?: throw .init(.unmet(.textureType(invalid.textureType)))
        case nil: ()
        }
        try RenderingError.require(destination.pixelFormat == pixelFormat, .pixelFormat(destination.pixelFormat))
        try RenderingError.require(destination.width == depth.width && destination.height == depth.height, .matchingExtent)
        try RenderingError.require(
            !StorageIdentity.overlaps(destination, depth) && !inputs.contains { texture in targets.contains { target in StorageIdentity.overlaps(texture, target) } }, .disjointStorage)
        let threads = min(pipeline.meshThreadExecutionWidth, pipeline.maxTotalThreadsPerMeshThreadgroup, Int(shader_ground_cover_capacity))
        let blades = bladesPerPatch ?? threads
        let validSpecies =
            UInt32(exactly: species.count) != nil
            && species.allSatisfy { item in
                item.height.lowerBound.isFinite && item.height.upperBound.isFinite && item.height.lowerBound > 0 && item.halfWidth.isFinite && item.halfWidth > 0 && item.flexibility.isFinite
                    && item.weight.isFinite && item.weight >= 0
                    && [item.color, item.rootColor ?? item.color, item.tipColor ?? item.color].allSatisfy { color in color.x.isFinite && color.y.isFinite && color.z.isFinite }
            }
        let weighted = species.filter { $0.weight > 0 }
        let weights = Array(weighted.map { Double($0.weight) }.reductions(0, +).dropFirst())
        let scalar = [worldBoundsXZ.x, worldBoundsXZ.y, worldBoundsXZ.z, worldBoundsXZ.w, camera.x, camera.y, camera.z, lodDistance, wind.x, wind.y, wind.z, time, clumpSize, swayFloor, farThinning]
        let wavelength = gusts.wavelength ?? max(clumpSize, species.lazy.map(\.height.upperBound).max() ?? 0)
        let advection = gusts.advection ?? SIMD2(wind.x, wind.z)
        let origin = advection * time
        let phase = gusts.evolution * time
        try RenderingError.require(
            validSpecies && !weighted.isEmpty && patches.x > 0 && patches.y > 0 && UInt64(patches.x) * UInt64(patches.y) <= UInt64(pipeline.maxTotalThreadgroupsPerMeshGrid) && blades > 0
                && blades <= threads && scalar.allSatisfy(\.isFinite) && worldBoundsXZ.z > 0 && worldBoundsXZ.w > 0 && lodDistance > 0 && clumpSize >= 0 && 0...1 ~= swayFloor && 0...1 ~= farThinning
                && cover.picture == nil && wavelength.isFinite && wavelength > 0 && origin.x.isFinite && origin.y.isFinite && phase.isFinite && 0...1 ~= terrainAlignment && 0...1 ~= clustering
                && 0...1 ~= taper.x && 0...taper.x ~= taper.y && distantWidth.isFinite && distantWidth > 0, .parameters)
        let total = weights.last ?? 1
        let traits = zip(weighted, weights).map { item, cumulative in
            GroundCoverSpeciesRecord(
                height: SIMD2(item.height.lowerBound, item.height.upperBound), halfWidth: item.halfWidth, flexibility: item.flexibility, tint: SIMD4(item.color, 1),
                root: item.rootColor.map { SIMD4($0, 1) } ?? .zero, tip: item.tipColor.map { SIMD4($0, 1) } ?? .zero, cumulativeWeight: Float(cumulative / total))
        }
        let aspect = Double(worldBoundsXZ.w) * Double(patches.x) / (Double(worldBoundsXZ.z) * Double(patches.y))
        let rows = Int(min(Double(blades), max(1, (Double(blades) * aspect).squareRoot().rounded())))
        let record = GroundCoverRecord(
            cover: cover.record(at: Double(time)), clip: clipFromWorld, bounds: worldBoundsXZ, viewer: SIMD4(camera, lodDistance), wind: wind, gustOrigin: origin, patches: patches,
            blades: UInt32(blades), species: UInt32(traits.count), rows: UInt32(rows), seed: seed, clump: clumpSize, sway: swayFloor, thinning: farThinning, gustWavelength: wavelength,
            gustPhase: phase, terrainAlignment: terrainAlignment, taper: taper, clustering: clustering, distantWidth: distantWidth)
        let frame = try graph.scratch.allocate(record).binding
        let growth = try graph.scratch.allocate(traits.span).binding
        let arguments = [frame, growth]
        let table = try graph.argumentTable(buffers: arguments, textures: [terrain, density])
        let pass = MTL4RenderPassDescriptor.color(destination, load: .load)
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .load
        pass.depthAttachment.storeAction = .store
        let resources: [any MTLAllocation] = [terrain, density] + arguments.compactMap(\.allocation)
        let usages = resources.map { PassResourceUsage(resource: $0, access: .read(stages: .mesh)) }
        try graph.renderPass(descriptor: pass, label: "Ground cover", usages: usages) { scope in
            scope.setRenderPipelineState(pipeline)
            scope.setDepthStencilState(depthState)
            scope.setArgumentTable(table, atStages: .mesh)
            scope.encoder.drawMeshThreadgroups(
                threadgroupsPerGrid: MTLSize(width: Int(patches.x), height: Int(patches.y), depth: 1), threadsPerObjectThreadgroup: MTLSize(width: 1, height: 1, depth: 1),
                threadsPerMeshThreadgroup: MTLSize(width: blades, height: 1, depth: 1))
        }
    }
}
