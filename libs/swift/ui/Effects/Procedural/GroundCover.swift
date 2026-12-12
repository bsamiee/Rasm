public import Encoding
internal import Foundation
@unsafe @preconcurrency public import Metal
public import Rendering
public import simd

// --- [SERVICES] ------------------------------------------------------------------------

public struct GroundCover: Sendable {
    public struct Species: Equatable, Sendable {
        public let height: ClosedRange<Float>
        public let halfWidth: Float
        public let flexibility: Float
        public let color: SIMD3<Float>

        public init(height: ClosedRange<Float>, halfWidth: Float, flexibility: Float, color: SIMD3<Float>) {
            self.height = height
            self.halfWidth = halfWidth
            self.flexibility = flexibility
            self.color = color
        }
    }

    private let device: any MTLDevice
    private let pipeline: any MTLRenderPipelineState
    private let depthState: any MTLDepthStencilState
    private let pixelFormat: MTLPixelFormat
    private let sampleCount: Int

    // --- [PIPELINE]

    public init(device: any MTLDevice, pixelFormat: MTLPixelFormat, sampleCount: Int = 1, depthCompare: MTLCompareFunction = .lessEqual) throws(DomainError<MetalPipelineReason>) {
        try requireProcedural(device.supportsFamily(.apple7) && pixelFormat != .invalid && sampleCount > 0 && device.supportsTextureSampleCount(sampleCount), subject: "Ground cover pipeline")
        let library = try PipelineLibrary.loadEffectsLibrary(device: device)
        let mesh = MTL4LibraryFunctionDescriptor()
        mesh.library = library
        mesh.name = "ground_cover"
        let fragment = MTL4LibraryFunctionDescriptor()
        fragment.library = library
        fragment.name = "ground_cover_ink"
        let descriptor = MTL4MeshRenderPipelineDescriptor()
        descriptor.meshFunctionDescriptor = mesh
        descriptor.fragmentFunctionDescriptor = fragment
        descriptor.colorAttachments[0]?.pixelFormat = pixelFormat
        descriptor.rasterSampleCount = sampleCount
        let depth = MTLDepthStencilDescriptor()
        depth.depthCompareFunction = depthCompare
        depth.isDepthWriteEnabled = true
        let depthState = device.makeDepthStencilState(descriptor: depth)
        self.device = device
        self.pixelFormat = pixelFormat
        self.sampleCount = sampleCount
        self.depthState =
            switch depthState {
            case let depthState?: depthState
            case nil: throw .init(subject: "Ground cover", reason: .resourceCreationFailed("MTLDepthStencilState"))
            }
        pipeline = try DomainError<MetalPipelineReason>.catching(subject: "Ground cover", as: { (error: any Error) in .pipelineCompilationFailed("ground_cover", error as NSError) }) {
            try device.makeCompiler(descriptor: MTL4CompilerDescriptor()).makeRenderPipelineState(descriptor: descriptor, compilerTaskOptions: nil)
        }
    }

    // --- [ENCODING]

    public func encode(
        terrain: any MTLTexture, density: any MTLTexture, destination: any MTLTexture, depth: any MTLTexture, species: [Species], patches: SIMD2<UInt32>, worldBoundsXZ: SIMD4<Float>,
        clipFromWorld: simd_float4x4, camera: SIMD3<Float>, lodDistance: Float, wind: SIMD3<Float>, time: Float, into graph: inout PassGraph, bladesPerPatch: Int = 32, seed: UInt32 = 0
    ) throws(DomainError<MetalPipelineReason>) {
        let validTargets = [destination, depth].allSatisfy { texture in
            texture.device === device && texture.sampleCount == sampleCount && texture.usage.contains(.renderTarget)
        } && destination.pixelFormat == pixelFormat && destination.width == depth.width && destination.height == depth.height && !StorageIdentity.overlaps(destination, depth)
        let inputs: [any MTLTexture] = [terrain, density]
        let validInputs = inputs.allSatisfy { texture in
            let aliasesAttachment = StorageIdentity.overlaps(texture, destination) || StorageIdentity.overlaps(texture, depth)
            return texture.device === device && texture.textureType == .type2D && !aliasesAttachment
        }
        let validSpecies =
            !species.isEmpty && UInt32(exactly: species.count) != nil
            && species.allSatisfy { item in
                item.height.lowerBound.isFinite && item.height.upperBound.isFinite && item.height.lowerBound > 0 && item.halfWidth.isFinite && item.halfWidth > 0 && item.flexibility.isFinite
            }
        let scalar = [worldBoundsXZ.x, worldBoundsXZ.y, worldBoundsXZ.z, worldBoundsXZ.w, camera.x, camera.y, camera.z, lodDistance, wind.x, wind.y, wind.z, time]
        try requireProcedural(
            graph.commandQueue.device === device && validTargets && validInputs && validSpecies && patches.x > 0 && patches.y > 0 && UInt64(patches.x) * UInt64(patches.y) <= UInt64(UInt32.max / 32) && 1...32 ~= bladesPerPatch
                && scalar.allSatisfy(\.isFinite) && worldBoundsXZ.z > 0 && worldBoundsXZ.w > 0 && lodDistance > 0, subject: "Ground cover")
        let traits = species.map { item in SIMD4(item.height.lowerBound, item.height.upperBound, item.halfWidth, item.flexibility) }
        let colors = species.map { item in SIMD4(item.color.x, item.color.y, item.color.z, 1) }
        let clip = try graph.scratch.allocate(clipFromWorld).gpuAddress
        let world = try graph.scratch.allocate(worldBoundsXZ).gpuAddress
        let viewer = try graph.scratch.allocate(SIMD4(camera.x, camera.y, camera.z, lodDistance)).gpuAddress
        let sway = try graph.scratch.allocate(SIMD4(wind.x, wind.y, wind.z, time)).gpuAddress
        let growth = try graph.scratch.allocate(traits.span).gpuAddress
        let palette = try graph.scratch.allocate(colors.span).gpuAddress
        let count = try graph.scratch.allocate(SIMD4(UInt32(bladesPerPatch), UInt32(species.count), seed, 0)).gpuAddress
        let grid = try graph.scratch.allocate(patches).gpuAddress
        let table = try graph.argumentTable(buffers: [clip, world, viewer, sway, growth, palette, count, grid].map(BufferBinding.address), textures: [terrain, density])
        let pass = MTL4RenderPassDescriptor()
        pass.colorAttachments[0]?.texture = destination
        pass.colorAttachments[0]?.loadAction = .load
        pass.colorAttachments[0]?.storeAction = .store
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .load
        pass.depthAttachment.storeAction = .store
        let usages = [
            PassResourceUsage(resource: terrain, access: .read(stages: .mesh)), PassResourceUsage(resource: density, access: .read(stages: .mesh)),
            PassResourceUsage(resource: destination, access: .readWrite(stages: .fragment)), PassResourceUsage(resource: depth, access: .readWrite(stages: .fragment))
        ]
        try graph.renderPass(descriptor: pass, label: "Ground cover", usages: usages) { scope in
            scope.setRenderPipelineState(pipeline)
            scope.setDepthStencilState(depthState)
            scope.setArgumentTable(table, atStages: .mesh)
            scope.encoder.drawMeshThreadgroups(
                threadgroupsPerGrid: MTLSize(width: Int(patches.x), height: Int(patches.y), depth: 1), threadsPerObjectThreadgroup: MTLSize(width: 1, height: 1, depth: 1),
                threadsPerMeshThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
        }
    }
}
