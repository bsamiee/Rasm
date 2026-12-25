internal import Algorithms
internal import EffectsLayout
internal import Foundation
@unsafe @preconcurrency public import Metal
public import Rendering
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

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
        public let shades: simd_float4x3
        public let colorVariation: Float
        public let lean: ClosedRange<Float>
        public let droop: Float
        public let mostDroop: Float

        public init(
            height: ClosedRange<Float>, halfWidth: Float, flexibility: Float, color: SIMD3<Float>, weight: Float = 1, rootColor: SIMD3<Float>? = nil, tipColor: SIMD3<Float>? = nil,
            shades: simd_float4x3 = simd_float4x3(SIMD3(0.32, 0.36, 0.28), SIMD3(0.64, 0.68, 0.58), SIMD3(0.94, 0.96, 0.84), SIMD3(1.18, 1.14, 0.78)), colorVariation: Float = 0.16,
            lean: ClosedRange<Float> = 0.104...0.26, droop: Float = 0.32, mostDroop: Float = 0.28
        ) {
            self.height = height
            self.halfWidth = halfWidth
            self.flexibility = flexibility
            self.color = color
            self.weight = weight
            let shaded = simd_float3x3(diagonal: color) * shades
            self.shades = simd_float4x3(rootColor ?? shaded.columns.0, shaded.columns.1, shaded.columns.2, tipColor ?? shaded.columns.3)
            self.colorVariation = colorVariation
            self.lean = lean
            self.droop = droop
            self.mostDroop = mostDroop
        }

        fileprivate func reach(in wind: Float, distantWidth: Float) -> Float {
            height.upperBound * (1 + (1 + droop) * (abs(flexibility) * wind + lean.upperBound)) + halfWidth * max(1, distantWidth)
        }

        fileprivate var isValid: Bool {
            let numbers = [height.upperBound, halfWidth, flexibility, weight, colorVariation, lean.upperBound, droop, mostDroop]
            let colors = [color, shades.columns.0, shades.columns.1, shades.columns.2, shades.columns.3]
            return (numbers + colors.flatMap { [$0.x, $0.y, $0.z] }).allSatisfy(\.isFinite) && [height.lowerBound, halfWidth].allSatisfy { $0 > 0 }
                && [weight, lean.lowerBound, droop, mostDroop].allSatisfy { $0 >= 0 } && 0...1 ~= colorVariation
        }
    }

    private let pipeline: any MTLRenderPipelineState
    private let depthState: any MTLDepthStencilState
    private let pixelFormat: MTLPixelFormat
    private let sampleCount: Int

    public init(device: any MTLDevice, pixelFormat: MTLPixelFormat, sampleCount: Int = 1, depthCompare: MTLCompareFunction = .lessEqual) throws(RenderingError) {
        try RenderingError.require(device.supportsFamily(.apple7), .deviceFamily(.apple7))
        try RenderingError.require(pixelFormat != .invalid, .pixelFormat(pixelFormat))
        try RenderingError.require(sampleCount > 0 && device.supportsTextureSampleCount(sampleCount), .sampleCount(sampleCount))
        let library = try PipelineLibrary.loadEffectsLibrary(device: device, bundle: EffectLibrary.bundle)
        func stage(_ name: String) -> MTL4LibraryFunctionDescriptor {
            let function = MTL4LibraryFunctionDescriptor()
            function.library = library
            function.name = name
            return function
        }
        let descriptor = MTL4MeshRenderPipelineDescriptor()
        descriptor.options = MTL4PipelineOptions(reflection: [])
        descriptor.objectFunctionDescriptor = stage("ground_cover_cull")
        descriptor.meshFunctionDescriptor = stage("ground_cover")
        descriptor.fragmentFunctionDescriptor = stage("ground_cover_ink")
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
        let mapError: (NSError) -> RenderingError.Reason = { error in .pipelineCompilationFailed("ground_cover", error) }
        let pipeline = try RenderingError.bridging(as: mapError) {
            try device.makeCompiler(descriptor: MTL4CompilerDescriptor()).makeRenderPipelineState(descriptor: descriptor, compilerTaskOptions: nil)
        }
        self.pipeline = pipeline
    }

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
        try RenderingError.require(targets.allSatisfy { $0.sampleCount == sampleCount }, .sampleCount(sampleCount))
        try RenderingError.require(inputs.allSatisfy { $0.textureType == .type2D }, .textureType(.type2D))
        try RenderingError.require(destination.pixelFormat == pixelFormat, .pixelFormat(destination.pixelFormat))
        try RenderingError.require(destination.width == depth.width && destination.height == depth.height, .matchingExtent)
        try RenderingError.require(!StorageIdentity.overlaps(destination, depth), .disjointStorage)
        let threads = min(pipeline.meshThreadExecutionWidth, pipeline.maxTotalThreadsPerMeshThreadgroup, GroundCoverRecord.groupCapacity)
        let blades = bladesPerPatch ?? threads
        let batch = min(pipeline.objectThreadExecutionWidth, pipeline.maxTotalThreadsPerObjectThreadgroup, GroundCoverRecord.groupCapacity)
        let weighted = species.filter { $0.weight > 0 }
        let weights = Array(weighted.map { Double($0.weight) }.reductions(0, +).dropFirst())
        let scalar = [worldBoundsXZ.x, worldBoundsXZ.y, worldBoundsXZ.z, worldBoundsXZ.w, camera.x, camera.y, camera.z, lodDistance, wind.x, wind.y, wind.z, time, clumpSize, swayFloor, farThinning]
        let wavelength = gusts.wavelength ?? max(clumpSize, species.lazy.map(\.height.upperBound).max() ?? 0)
        let advection = gusts.advection ?? SIMD2(wind.x, wind.z)
        let origin = advection * time
        let phase = gusts.evolution * time
        let reach = weighted.lazy.map { $0.reach(in: simd_length(wind), distantWidth: distantWidth) }.max() ?? 0
        try RenderingError.require(
            UInt32(exactly: species.count) != nil && species.allSatisfy(\.isValid) && !weighted.isEmpty && patches.x > 0 && patches.y > 0
                && UInt64(patches.x) * UInt64(patches.y) <= UInt64(GroundCoverRecord.mostPatches) && blades > 0
                && blades <= threads && scalar.allSatisfy(\.isFinite) && worldBoundsXZ.z > 0 && worldBoundsXZ.w > 0 && lodDistance > 0 && clumpSize >= 0 && 0...1 ~= swayFloor && 0...1 ~= farThinning
                && cover.picture == nil && wavelength.isFinite && wavelength > 0 && origin.x.isFinite && origin.y.isFinite && phase.isFinite && 0...1 ~= terrainAlignment && 0...1 ~= clustering
                && 0...1 ~= taper.x && 0...taper.x ~= taper.y && distantWidth.isFinite && distantWidth > 0 && reach.isFinite, .parameters)
        let total = weights.last ?? 1
        let traits = zip(weighted, weights).map { item, cumulative in
            GroundCoverSpeciesRecord(
                tint: SIMD4(item.color, 1), ink: item.shades, height: SIMD2(item.height.lowerBound, item.height.upperBound), lean: SIMD2(item.lean.lowerBound, item.lean.upperBound),
                droop: SIMD2(item.droop, item.mostDroop), halfWidth: item.halfWidth, flexibility: item.flexibility, tintSpread: item.colorVariation, cumulativeWeight: Float(cumulative / total))
        }
        let aspect = Double(worldBoundsXZ.w) * Double(patches.x) / (Double(worldBoundsXZ.z) * Double(patches.y))
        let rows = Int(min(Double(blades), max(1, (Double(blades) * aspect).squareRoot().rounded())))
        let record = GroundCoverRecord(
            cover: cover.record(at: Double(time)), clip: clipFromWorld, bounds: worldBoundsXZ, viewer: SIMD4(camera, lodDistance), wind: wind, gustOrigin: origin, patches: patches,
            blades: UInt32(blades), species: UInt32(traits.count), rows: UInt32(rows), seed: seed, clump: clumpSize, sway: swayFloor, thinning: farThinning, gustWavelength: wavelength,
            gustPhase: phase, terrainAlignment: terrainAlignment, taper: taper, clustering: clustering, distantWidth: distantWidth, reach: reach)
        let frame = try graph.scratch.allocate(record).binding
        let growth = try graph.scratch.allocate(traits.span).binding
        let arguments = [frame, growth]
        let table = try graph.argumentTable(buffers: arguments, textures: [terrain, density])
        let pass = MTL4RenderPassDescriptor.color(destination, load: .load)
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .load
        pass.depthAttachment.storeAction = .store
        let resources: [any MTLAllocation] = [terrain, density] + arguments.compactMap(\.allocation)
        let usages = resources.map { PassResourceUsage(resource: $0, access: .read(stages: [.object, .mesh])) }
        try graph.renderPass(descriptor: pass, label: "Ground cover", usages: usages) { scope in
            scope.setRenderPipelineState(pipeline)
            scope.setDepthStencilState(depthState)
            scope.setArgumentTable(table, atStages: [.object, .mesh])
            scope.encoder.drawMeshThreads(
                threadsPerGrid: MTLSize(width: Int(patches.x), height: Int(patches.y), depth: 1), threadsPerObjectThreadgroup: MTLSize(width: batch / 4, height: 4, depth: 1),
                threadsPerMeshThreadgroup: MTLSize(width: blades, height: 1, depth: 1))
        }
    }
}
