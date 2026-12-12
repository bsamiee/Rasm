internal import Algorithms
public import Encoding
public import Foundation
@unsafe @preconcurrency public import Metal
@unsafe @preconcurrency internal import MetalFX
public import QuartzCore
internal import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

private struct Dispatch: Sendable {
    enum Grid: Sendable {
        case threads(MTLSize, MTLSize)
        case threadgroups(MTLSize, MTLSize)
    }

    let name: String
    let pipeline: any MTLComputePipelineState
    let arguments: ReflectedArguments
    let grid: Grid

    var usages: [PassResourceUsage] { arguments.usages }

    func encode(table: (any MTL4ArgumentTable)?, into scope: inout ComputePassScope) {
        scope.setComputePipelineState(pipeline)
        scope.setArgumentTable(table)
        arguments.threadgroupMemory.forEach { binding in scope.setThreadgroupMemoryLength(binding.length, atIndex: binding.index) }
        switch grid {
        case .threads(let threads, let group): scope.dispatchThreads(threads, threadsPerThreadgroup: group)
        case .threadgroups(let groups, let threads): scope.dispatchThreadgroups(groups, threadsPerThreadgroup: threads)
        }
    }
}

private struct VectorRasterPass: Sendable {
    let target: any MTLTexture
    let winding: any MTLTexture
    let windingPipeline: any MTLRenderPipelineState
    let resolvePipeline: any MTLRenderPipelineState
    let geometry: VectorGeometryBuffers
    let primitiveCount: Int
    let background: SIMD4<Float>

    func encode(into graph: inout PassGraph) throws(DomainError<MetalPipelineReason>) {
        let vertex = try graph.argumentTable(buffers: [.buffer(geometry.uniforms), .buffer(geometry.primitives)])
        let windingArguments = try graph.argumentTable(buffers: [.address(0), .buffer(geometry.primitives), .buffer(geometry.molecules)])
        let resolveArguments = try graph.argumentTable(buffers: [
            .address(0), .buffer(geometry.primitives), .buffer(geometry.molecules), .address(0), .address(0), .buffer(geometry.clipSpans), .buffer(geometry.clips)
        ])
        let descriptor = MTL4RenderPassDescriptor()
        descriptor.colorAttachments[0]?.texture = target
        descriptor.colorAttachments[0]?.loadAction = .clear
        descriptor.colorAttachments[0]?.storeAction = .store
        descriptor.colorAttachments[0]?.clearColor = MTLClearColorMake(
            Double(background.x * background.w), Double(background.y * background.w), Double(background.z * background.w), Double(background.w))
        descriptor.colorAttachments[1]?.texture = winding
        descriptor.colorAttachments[1]?.loadAction = .clear
        descriptor.colorAttachments[1]?.storeAction = .dontCare
        try graph.renderPass(descriptor: descriptor, label: "Vector raster") { scope in
            scope.setArgumentTable(vertex, atStages: .vertex)
            (0..<primitiveCount).forEach { primitive in
                scope.setRenderPipelineState(windingPipeline)
                scope.setArgumentTable(windingArguments, atStages: .fragment)
                scope.drawPrimitives(primitiveType: .triangleStrip, vertexStart: 0, vertexCount: 4, baseInstance: primitive)
                scope.setRenderPipelineState(resolvePipeline)
                scope.setArgumentTable(resolveArguments, atStages: .fragment)
                scope.drawPrimitives(primitiveType: .triangleStrip, vertexStart: 0, vertexCount: 4, baseInstance: primitive)
            }
        }
    }
}

private enum PreparedPass: Sendable {
    case dispatch(Dispatch)
    case draw(Pass.Draw, pipeline: any MTLRenderPipelineState, vertex: ReflectedArguments, fragment: ReflectedArguments)
    case mesh(Pass.Mesh, object: ReflectedArguments, mesh: ReflectedArguments, fragment: ReflectedArguments)
    case copy(source: any MTLTexture, target: any MTLTexture)
    case spatial(source: any MTLTexture, target: any MTLTexture, scaler: any MTL4FXSpatialScaler)
    case temporal(TemporalUpscaler.Frame, TemporalUpscaler)
    case model(name: String, pipeline: any MTL4MachineLearningPipelineState, arguments: ReflectedArguments)
    case vector(pipeline: any MTLComputePipelineState, buffers: VectorSceneBuffers, target: any MTLTexture)
    case vectorRaster(VectorRasterPass)
    case native(label: String, usages: [PassResourceUsage], body: @Sendable (inout ComputePassScope) throws -> Void)

    var label: String {
        switch self {
        case .dispatch(let dispatch): dispatch.name
        case .draw(let draw, _, _, _): "\(draw.vertex)+\(draw.fragment)"
        case .mesh(let draw, _, _, _): draw.pipeline.label ?? "Mesh draw"
        case .copy: "Texture copy"
        case .spatial: "MetalFX spatial"
        case .temporal: "MetalFX temporal"
        case .model(let name, _, _): name
        case .vector: "Vector resolve"
        case .vectorRaster: "Vector raster"
        case .native(let label, _, _): label
        }
    }

    enum Encoding { case compute, standalone }

    var encoding: Encoding { dispatch == nil ? .standalone : .compute }

    var dispatch: Dispatch? {
        switch self {
        case .dispatch(let dispatch): dispatch
        default: nil
        }
    }

    func encode(into graph: inout PassGraph) throws(DomainError<MetalPipelineReason>) {
        switch self {
        case .dispatch(let dispatch):
            let table = try dispatch.arguments.makeTable(in: &graph)
            try graph.computePass(label: dispatch.name, usages: dispatch.usages) { scope in dispatch.encode(table: table, into: &scope) }
        case .draw(let draw, let pipeline, let vertex, let fragment):
            let vertexTable = try vertex.makeTable(in: &graph)
            let fragmentTable = try fragment.makeTable(in: &graph)
            let descriptor = MTL4RenderPassDescriptor()
            descriptor.colorAttachments[0]?.texture = draw.target
            descriptor.colorAttachments[0]?.resolveTexture = draw.resolveTarget
            descriptor.colorAttachments[0]?.loadAction = draw.load
            descriptor.colorAttachments[0]?.storeAction = draw.resolveTarget == nil ? .store : .multisampleResolve
            descriptor.colorAttachments[0]?.clearColor = draw.clear
            try graph.renderPass(descriptor: descriptor, label: "\(draw.vertex)+\(draw.fragment)", usages: vertex.usages + fragment.usages) { scope in
                scope.setRenderPipelineState(pipeline)
                scope.setArgumentTable(vertexTable, atStages: .vertex)
                scope.setArgumentTable(fragmentTable, atStages: .fragment)
                scope.drawPrimitives(primitiveType: draw.primitive, vertexStart: 0, vertexCount: draw.vertexCount, instanceCount: draw.instances)
            }
        case .mesh(let draw, let object, let mesh, let fragment):
            let objectTable = try object.makeTable(in: &graph)
            let meshTable = try mesh.makeTable(in: &graph)
            let fragmentTable = try fragment.makeTable(in: &graph)
            let descriptor = MTL4RenderPassDescriptor()
            descriptor.colorAttachments[0]?.texture = draw.target
            descriptor.colorAttachments[0]?.loadAction = draw.load
            descriptor.colorAttachments[0]?.storeAction = .store
            try graph.renderPass(descriptor: descriptor, label: label, usages: object.usages + mesh.usages + fragment.usages) { scope in
                scope.setRenderPipelineState(draw.pipeline)
                scope.setArgumentTable(objectTable, atStages: .object)
                scope.setArgumentTable(meshTable, atStages: .mesh)
                scope.setArgumentTable(fragmentTable, atStages: .fragment)
                object.threadgroupMemory.forEach { binding in scope.encoder.setObjectThreadgroupMemoryLength(binding.length, index: binding.index) }
                scope.encoder.drawMeshThreadgroups(threadgroupsPerGrid: draw.groups, threadsPerObjectThreadgroup: draw.objectThreads, threadsPerMeshThreadgroup: draw.meshThreads)
            }
        case .copy(let source, let target):
            let usages = [PassResourceUsage(resource: source, access: .read(stages: .blit)), PassResourceUsage(resource: target, access: .write(stages: .blit))]
            try graph.computePass(label: "Texture copy", usages: usages) { scope in scope.copy(from: source, to: target) }
        case .spatial(let source, let target, let scaler):
            scaler.colorTexture = source
            scaler.outputTexture = target
            scaler.inputContentWidth = source.width
            scaler.inputContentHeight = source.height
            defer {
                scaler.colorTexture = nil
                scaler.outputTexture = nil
            }
            try graph.encode(scaler)
        case .temporal(let frame, let upscaler): try graph.encode(frame, using: upscaler)
        case .model(let name, let pipeline, let arguments):
            let table = try arguments.makeTable(in: &graph)
            let heap = try graph.scratch.intermediatesHeap(for: pipeline)
            let uses = arguments.usages + [PassResourceUsage(resource: heap, access: .readWrite(stages: .machineLearning))]
            try graph.machineLearningPass(label: name, usages: uses) { scope in
                scope.setPipelineState(pipeline)
                scope.setArgumentTable(table)
                scope.dispatchNetwork(intermediatesHeap: heap)
            }
        case .vector(let pipeline, let buffers, let target):
            let table = try buffers.bindResolve(output: target, into: &graph)
            let usages = [PassResourceUsage(resource: target, access: .write(stages: .dispatch))]
            try graph.computePass(label: "Vector resolve", usages: usages) { scope in
                scope.setComputePipelineState(pipeline)
                scope.setArgumentTable(table)
                let width = pipeline.threadExecutionWidth
                let height = min(buffers.viewportSize.height, pipeline.maxTotalThreadsPerThreadgroup / width)
                scope.dispatchThreads(buffers.viewportSize, threadsPerThreadgroup: MTLSize(width: width, height: height, depth: 1))
            }
        case .vectorRaster(let raster): try raster.encode(into: &graph)
        case .native(let label, let usages, let body):
            try graph.computePass(label: label, usages: usages) { scope throws(DomainError<MetalPipelineReason>) in
                do { try body(&scope) } catch let error as DomainError<MetalPipelineReason> { throw error } catch { throw .init(subject: label, reason: .invalidPassUsage(error.localizedDescription)) }
            }
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class Renderer: Sendable {
    private static let renderers = Mutex<[ObjectIdentifier: Renderer]>([:])
    private static let defaultDevice = MTLCreateSystemDefaultDevice()
    private static let reflection: MTL4ShaderReflection = [.bindingInfo, .bufferTypeInfo]

    public let device: any MTLDevice
    package let offscreen: FrameRing
    let imageContexts = Mutex<[Bool: ImageResources]>([:])
    private let libraries = Mutex<[URL: PipelineLibrary]>([:])
    private let pipelineArchive: URL?
    private let vectorPreparation: VectorPreparation

    public static var shared: Renderer {
        get throws(DomainError<MetalPipelineReason>) {
            switch defaultDevice {
            case let device?: try shared(for: device)
            case nil: throw .init(subject: "Renderer", reason: .resourceCreationFailed("System Metal device"))
            }
        }
    }

    public static func shared(for device: any MTLDevice) throws(DomainError<MetalPipelineReason>) -> Renderer {
        try renderers.withLock { renderers throws(DomainError<MetalPipelineReason>) in
            let key = ObjectIdentifier(device)
            switch renderers[key] {
            case let renderer?: return renderer
            case nil:
                let renderer = try Renderer(device: device)
                renderers[key] = renderer
                return renderer
            }
        }
    }

    public init(device: any MTLDevice, depth: RingDepth = .triple, pipelineArchive: URL? = nil) throws(DomainError<MetalPipelineReason>) {
        self.device = device
        self.pipelineArchive = pipelineArchive
        vectorPreparation = VectorPreparation(device: device)
        offscreen = try FrameRing(device: device, depth: depth, label: "Rendering.Offscreen")
    }

    public func pipelineLibrary(bundle: Bundle? = nil) throws(DomainError<MetalPipelineReason>) -> PipelineLibrary {
        let key = (bundle ?? .module).bundleURL
        return try libraries.withLock { libraries throws(DomainError<MetalPipelineReason>) in
            switch libraries[key] {
            case let library?: return library
            case nil:
                let archiveURL = key == Bundle.module.bundleURL ? pipelineArchive : nil
                let lookup: [any MTL4Archive] =
                    switch archiveURL {
                    case let url? where FileManager.default.fileExists(atPath: url.path(percentEncoded: false)):
                        [
                            try DomainError<MetalPipelineReason>.catching(
                                subject: url.lastPathComponent, as: { (error: any Error) in .archiveSerializationFailed(url.lastPathComponent, error as NSError) }
                            ) { try device.makeArchive(url: url) }
                        ]
                    default: []
                    }
                let library = try PipelineLibrary(
                    device: device, library: PipelineLibrary.loadEffectsLibrary(device: device, bundle: bundle), captureBinariesForArchive: archiveURL != nil, lookupArchives: lookup)
                libraries[key] = library
                return library
            }
        }
    }

    private func pipelineLibrary(_ source: Pass.Library?, bundle: Bundle?) throws(DomainError<MetalPipelineReason>) -> PipelineLibrary {
        switch source {
        case .rendering: try pipelineLibrary()
        case .bundle(let owner): try pipelineLibrary(bundle: owner)
        case .pipeline(let library) where library.device === device: library
        case .pipeline: throw .init(subject: "Renderer", reason: .invalidPassUsage("Shader library belongs to another Metal device"))
        case nil: try pipelineLibrary(bundle: bundle)
        }
    }

    public func flushPipelineArchive() async throws(DomainError<MetalPipelineReason>) {
        switch pipelineArchive {
        case let url?: try await pipelineLibrary().serializeArchive(to: url)
        case nil: ()
        }
    }

    public func run(_ passes: [Pass], bundle: Bundle? = nil, measurePasses: Bool = false) async throws(DomainError<MetalPipelineReason>) -> GPUCommitMetrics {
        let ticket = try await submit(passes, bundle: bundle, measurePasses: measurePasses)
        return try await ticket.completion()
    }

    public func run(bundle: Bundle? = nil, measurePasses: Bool = false, @PassBuilder _ passes: () throws -> [Pass]) async throws(DomainError<MetalPipelineReason>) -> GPUCommitMetrics {
        let program = try DomainError<MetalPipelineReason>.catching(as: Self.passBuildFailure, passes)
        return try await run(program, bundle: bundle, measurePasses: measurePasses)
    }

    public func frame(for target: any MTLTexture, at time: Double, on ring: FrameRing? = nil) -> Frame { Frame(target: target, time: time, history: (ring ?? offscreen).history) }

    public func render(
        into target: any MTLTexture, at time: Double, bundle: Bundle? = nil, @PassBuilder _ passes: (Frame) throws -> [Pass]
    ) async throws(DomainError<MetalPipelineReason>) -> GPUCommitMetrics {
        let frame = frame(for: target, at: time)
        let program = try DomainError<MetalPipelineReason>.catching(as: Self.passBuildFailure) { try passes(frame) }
        return try await run(program, bundle: bundle)
    }

    private static func passBuildFailure(_ error: any Error) -> MetalPipelineReason { (error as? DomainError<MetalPipelineReason>)?.reason ?? .invalidPassUsage(error.localizedDescription) }

    public func buildAccelerationStructure(
        _ descriptor: sending MTL4AccelerationStructureDescriptor, sizes: MTLAccelerationStructureSizes, reading resources: [any MTLAllocation], waitingFor: [QueueEventWait] = []
    ) async throws(DomainError<MetalPipelineReason>) -> any MTLAccelerationStructure {
        let label = "Acceleration structure build"
        let _: Void =
            switch sizes {
            case let sizes where device.supportsRaytracing && sizes.accelerationStructureSize > 0 && sizes.buildScratchBufferSize >= 0: ()
            default: throw .init(subject: label, reason: .invalidPassUsage("Unsupported ray tracing device or invalid build sizes"))
            }
        let structure: any MTLAccelerationStructure =
            switch device.makeAccelerationStructure(size: sizes.accelerationStructureSize) {
            case let structure?: structure
            case nil: throw .init(subject: label, reason: .resourceCreationFailed("MTLAccelerationStructure"))
            }
        let scratch: any MTLBuffer =
            switch device.makeBuffer(length: max(sizes.buildScratchBufferSize, 1), options: .storageModePrivate) {
            case let scratch?: scratch
            case nil: throw .init(subject: label, reason: .resourceCreationFailed("Acceleration structure scratch buffer"))
            }
        let uses =
            resources.map { PassResourceUsage(resource: $0, access: .read(stages: .accelerationStructure)) } + [
                PassResourceUsage(resource: structure, access: .write(stages: .accelerationStructure)), PassResourceUsage(resource: scratch, access: .write(stages: .accelerationStructure))
            ]
        let ticket = try await offscreen.submit(label: label, waitingFor: waitingFor) { graph throws(DomainError<MetalPipelineReason>) in
            try graph.computePass(label: label, usages: uses) { scope in
                scope.encoder.build(
                    destinationAccelerationStructure: structure, descriptor: descriptor, scratchBuffer: MTL4BufferRange(bufferAddress: scratch.gpuAddress, length: UInt64(scratch.length)))
            }
        }
        _ = try await offscreen.awaitCompletion(ticket)
        return structure
    }

    public func submit(
        _ passes: [Pass], on ring: FrameRing? = nil, bundle: Bundle? = nil, drawable: (any CAMetalDrawable)? = nil, presentation: DrawablePresentation = .immediate, label: String? = nil,
        waitingFor: [QueueEventWait] = [], signaling: [QueueEventSignal] = [], measurePasses: Bool = false
    ) async throws(DomainError<MetalPipelineReason>) -> GPUSubmission {
        try await submit(
            passes, on: ring, bundle: bundle, drawable: drawable, presentation: presentation, label: label, waitingFor: waitingFor, signaling: signaling, measurePasses: measurePasses, validate: {})
    }

    package func submit(
        _ passes: [Pass], on ring: FrameRing? = nil, bundle: Bundle? = nil, drawable: (any CAMetalDrawable)? = nil, presentation: DrawablePresentation = .immediate, label: String? = nil,
        waitingFor: [QueueEventWait] = [], signaling: [QueueEventSignal] = [], measurePasses: Bool = false, validate: @Sendable () throws(DomainError<MetalPipelineReason>) -> Void
    ) async throws(DomainError<MetalPipelineReason>) -> GPUSubmission {
        let ring = ring ?? offscreen
        let _: Void =
            switch ring.device {
            case let actual where actual === device: ()
            default: throw .init(subject: label ?? "Renderer", reason: .invalidPassUsage("Frame queue belongs to another Metal device"))
            }
        try validate()
        let ordered: [PreparedPass]
        switch passes.count {
        case 0: ordered = []
        case 1: ordered = [try await prepare(passes[0].operation, ring: ring, bundle: bundle)]
        default:
            let prepared = await withTaskGroup(of: (Int, Result<PreparedPass, DomainError<MetalPipelineReason>>).self) { group in
                passes.enumerated().forEach { index, pass in
                    group.addTask { [self] in
                        let prepared = await Result { () async throws(DomainError<MetalPipelineReason>) in try await prepare(pass.operation, ring: ring, bundle: bundle) }
                        return (index, prepared)
                    }
                }
                var results = [Result<PreparedPass, DomainError<MetalPipelineReason>>?](repeating: nil, count: passes.count)
                for await (index, outcome) in group { results[index] = outcome }
                return results
            }
            ordered = try prepared.map { outcome throws(DomainError<MetalPipelineReason>) in
                switch outcome {
                case let outcome?: try outcome.get()
                case nil: preconditionFailure("Every pass preparation produces a result")
                }
            }
        }
        let measurements = measurePasses && !ordered.isEmpty ? try PassMeasurements(labels: ordered.map(\.label), device: device) : nil
        return try await ring.submit(drawable: drawable, presentation: presentation, label: label, waitingFor: waitingFor, signaling: signaling, validate: validate) {
            graph throws(DomainError<MetalPipelineReason>) in
            switch measurements {
            case let measurements?:
                graph.measurements = measurements
                for (index, pass) in ordered.enumerated() {
                    graph.writeTimestamp(counterHeap: measurements.heap, index: index * 2)
                    try pass.encode(into: &graph)
                    graph.writeTimestamp(counterHeap: measurements.heap, index: index * 2 + 1)
                }
            case nil:
                for (encoding, passes) in ordered.lazy.chunked(on: \.encoding) {
                    switch encoding {
                    case .compute: try Self.encode(passes.compactMap(\.dispatch), into: &graph)
                    case .standalone: for pass in passes { try pass.encode(into: &graph) }
                    }
                }
            }
        }
    }

    private static func encode(_ dispatches: [Dispatch], into graph: inout PassGraph) throws(DomainError<MetalPipelineReason>) {
        let tables = try dispatches.map { dispatch throws(DomainError<MetalPipelineReason>) in try dispatch.arguments.makeTable(in: &graph) }
        let usages = dispatches.flatMap(\.usages)
        try graph.computePass(label: dispatches.first?.name, usages: usages) { scope in
            var tracking = BarrierTracker()
            zip(dispatches, tables).forEach { dispatch, table in
                let accesses = BarrierTracker.accesses(for: dispatch.usages)
                let dependencies = tracking.dependencies(for: accesses)
                switch dependencies.afterQueue {
                case []: ()
                case let stages: scope.barrier(afterEncoderStages: stages, beforeEncoderStages: dependencies.beforePass)
                }
                dispatch.encode(table: table, into: &scope)
                tracking.record(accesses, source: .encoder)
            }
        }
    }

    private func prepare(_ operation: Pass.Operation, ring: FrameRing, bundle: Bundle?) async throws(DomainError<MetalPipelineReason>) -> PreparedPass {
        if Task.isCancelled { throw .init(subject: "Renderer", reason: .cancelled) }
        switch operation {
        case .compute(let shader, let arguments, let grid):
            let (pipeline, name): (any MTLComputePipelineState, String) =
                switch shader {
                case .function(let name, let constants, let source):
                    (try await pipelineLibrary(source, bundle: bundle).computePipeline(functionName: name, constantValues: constants, reflection: Self.reflection), name)
                case .compiled(let pipeline): (pipeline, pipeline.label ?? "Compiled compute")
                }
            let reflection = try Self.reflected(pipeline.reflection?.bindings, label: name)
            let named =
                switch arguments {
                case .named(let arguments): arguments
                case .indexed(let bindings): try ReflectedArguments.named(bindings, reflected: reflection, label: name)
                }
            return try prepareDispatch(pipeline, reflection: reflection, name: name, arguments: named, grid: grid)
        case .draw(let draw):
            let label = "\(draw.vertex)+\(draw.fragment)"
            let _: Void =
                switch (draw.target.device === device, draw.target.usage.contains(.renderTarget), draw.vertexCount >= 0, draw.instances >= 0) {
                case (true, true, true, true): ()
                default: throw .init(subject: label, reason: .invalidPassUsage("Invalid draw target or primitive count"))
                }
            let _: Void =
                switch draw.resolveTarget {
                case let resolve?
                where draw.target.sampleCount > 1 && resolve.sampleCount == 1 && resolve.device === device && resolve.pixelFormat == draw.target.pixelFormat && resolve.width == draw.target.width
                    && resolve.height == draw.target.height:
                    ()
                case nil: ()
                case .some: throw .init(subject: label, reason: .invalidPassUsage("Invalid multisample resolve target"))
                }
            let pipeline = try await pipelineLibrary(draw.library, bundle: bundle).renderPipeline(
                vertexFunction: draw.vertex, fragmentFunction: draw.fragment, colorPixelFormats: [draw.target.pixelFormat], blendModes: [draw.blend], rasterSampleCount: draw.target.sampleCount,
                functionConstants: draw.constants, reflection: Self.reflection)
            let vertex = try Self.reflected(pipeline.reflection?.vertexBindings, label: label)
            let fragment = try Self.reflected(pipeline.reflection?.fragmentBindings, label: label)
            try ReflectedArguments.validateNames(draw.arguments, reflected: vertex + fragment, label: label)
            try ReflectedArguments.validateNames(draw.vertexArguments, reflected: vertex, label: label)
            try ReflectedArguments.validateNames(draw.fragmentArguments, reflected: fragment, label: label)
            let vertexArguments = draw.arguments.merging(draw.vertexArguments) { _, value in value }
            let fragmentArguments = draw.arguments.merging(draw.fragmentArguments) { _, value in value }
            return .draw(
                draw, pipeline: pipeline, vertex: try ReflectedArguments(vertex, arguments: vertexArguments, stages: .vertex, label: label, device: device),
                fragment: try ReflectedArguments(fragment, arguments: fragmentArguments, stages: .fragment, label: label, device: device))
        case .mesh(let draw):
            let label = draw.pipeline.label ?? "Mesh draw"
            let deviceLimit = device.maxThreadsPerThreadgroup
            let objectLimit = max(draw.pipeline.maxTotalThreadsPerObjectThreadgroup, 1)
            let _: Void =
                switch draw.target.device === device && draw.pipeline.device === device && draw.target.usage.contains(.renderTarget) && Self.positive(draw.groups)
                    && Self.validGroup(draw.objectThreads, total: objectLimit, limit: deviceLimit)
                    && Self.validGroup(draw.meshThreads, total: draw.pipeline.maxTotalThreadsPerMeshThreadgroup, limit: deviceLimit)
                {
                case true: ()
                case false: throw .init(subject: label, reason: .invalidPassUsage("Invalid mesh target or dispatch dimensions"))
                }
            let object = try Self.reflected(draw.pipeline.reflection?.objectBindings, label: label)
            let mesh = try Self.reflected(draw.pipeline.reflection?.meshBindings, label: label)
            let fragment = try Self.reflected(draw.pipeline.reflection?.fragmentBindings, label: label)
            try ReflectedArguments.validateNames(draw.arguments, reflected: object + mesh + fragment, label: label)
            return .mesh(
                draw, object: try ReflectedArguments(object, arguments: draw.arguments, stages: .object, label: label, device: device),
                mesh: try ReflectedArguments(mesh, arguments: draw.arguments, stages: .mesh, label: label, device: device),
                fragment: try ReflectedArguments(fragment, arguments: draw.arguments, stages: .fragment, label: label, device: device))
        case .copy(let source, let target):
            let sameLayout =
                source.width == target.width && source.height == target.height && source.depth == target.depth && source.pixelFormat == target.pixelFormat && source.textureType == target.textureType
                && source.sampleCount == target.sampleCount && source.arrayLength == target.arrayLength && source.mipmapLevelCount == target.mipmapLevelCount
            switch source.device === device && target.device === device && source !== target && sameLayout && !source.isFramebufferOnly && !target.isFramebufferOnly
                && source.storageMode != .memoryless && target.storageMode != .memoryless
            {
            case true: return .copy(source: source, target: target)
            case false: throw .init(subject: "Texture copy", reason: .invalidPassUsage("Copy textures must be distinct and have matching device, format and layout"))
            }
        case .spatial(let source, let target, let mode):
            let scaler = try ring.history.metalFX.spatial(source: source, target: target, mode: mode, device: device)
            return .spatial(source: source, target: target, scaler: scaler)
        case .temporal(let frame, let upscaler): return .temporal(frame, upscaler)
        case .model(let name, let arguments, let dimensions, let source):
            let library = try pipelineLibrary(source, bundle: bundle)
            let baseline = try await library.machineLearningPipeline(functionName: name, inputDimensions: dimensions)
            let bindings = try Self.reflected(baseline.reflection?.bindings, label: name)
            try ReflectedArguments.validateNames(arguments, reflected: bindings, label: name)
            let inputShapes = bindings.compactMap { binding -> (index: Int, actual: [Int], reflected: [Int]?)? in
                switch (binding as? any MTLTensorBinding, binding.access, arguments[binding.name]) {
                case (let tensor?, .readOnly, .tensor(let input)): (binding.index, input.dimensions.extents, tensor.dimensions?.extents)
                default: nil
                }
            }
            let actual = Dictionary(uniqueKeysWithValues: inputShapes.map { ($0.index, $0.actual) })
            switch dimensions.allSatisfy({ actual[$0.key] == $0.value }) {
            case true: ()
            case false: throw .init(subject: name, reason: .invalidPassUsage("Explicit model shapes must match the tensors at those input slots"))
            }
            let specialized = Dictionary(uniqueKeysWithValues: inputShapes.filter { $0.reflected != $0.actual }.map { ($0.index, $0.actual) })
            let effective = specialized.merging(dimensions) { _, stated in stated }
            let pipeline = effective == dimensions ? baseline : try await library.machineLearningPipeline(functionName: name, inputDimensions: effective)
            let reflection = try Self.reflected(pipeline.reflection?.bindings, label: name)
            let bound = try ReflectedArguments(reflection, arguments: arguments, stages: .machineLearning, label: name, device: device)
            return .model(name: name, pipeline: pipeline, arguments: bound)
        case .vector(let scene, let target):
            let _: Void =
                switch target {
                case let texture where texture.device === device && texture.textureType == .type2D && texture.width == scene.viewportWidth && texture.height == scene.viewportHeight: ()
                default: throw .init(subject: "Vector resolve", reason: .invalidPassUsage("Vector resolve requires a 2D texture with the scene extent on this device"))
                }
            let library = try pipelineLibrary()
            switch target.usage {
            case let usage where usage.contains(.shaderWrite):
                let buffers = try await vectorPreparation.binned(for: scene, ring: ring, library: library)
                let pipeline = try await library.computePipeline(functionName: "vector_resolve_compute")
                return .vector(pipeline: pipeline, buffers: buffers, target: target)
            case let usage where usage.contains(.renderTarget): return .vectorRaster(try await prepareVectorRaster(scene: scene, target: target, library: library))
            default: throw .init(subject: "Vector resolve", reason: .invalidPassUsage("Vector output requires shader-write or render-target usage"))
            }
        case .native(let label, let usages, let body): return .native(label: label, usages: usages, body: body)
        }
    }

    private func prepareVectorRaster(scene: VectorSceneData, target: any MTLTexture, library: PipelineLibrary) async throws(DomainError<MetalPipelineReason>) -> VectorRasterPass {
        let windingFormat: MTLPixelFormat = .rgba32Float
        let formats = [target.pixelFormat, windingFormat]
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: windingFormat, width: target.width, height: target.height, mipmapped: false)
        descriptor.storageMode = .memoryless
        descriptor.usage = .renderTarget
        let windingTexture: any MTLTexture =
            switch device.makeTexture(descriptor: descriptor) {
            case let texture?: texture
            case nil: throw .init(subject: "Vector raster", reason: .resourceCreationFailed("Winding attachment"))
            }
        async let winding = Result { () async throws(DomainError<MetalPipelineReason>) in
            try await library.renderPipeline(vertexFunction: "vector_quad_vertex", fragmentFunction: "vector_winding_fragment", colorPixelFormats: formats, writeMasks: [[], .all])
        }
        async let resolve = Result { () async throws(DomainError<MetalPipelineReason>) in
            try await library.renderPipeline(vertexFunction: "vector_quad_vertex", fragmentFunction: "vector_resolve_fragment", colorPixelFormats: formats)
        }
        async let geometry = Result { () async throws(DomainError<MetalPipelineReason>) in try await vectorPreparation.raster(for: scene) }
        return VectorRasterPass(
            target: target, winding: windingTexture, windingPipeline: try await winding.get(), resolvePipeline: try await resolve.get(), geometry: try await geometry.get(),
            primitiveCount: scene.primitives.count, background: scene.backgroundColor)
    }

    private func prepareDispatch(
        _ pipeline: any MTLComputePipelineState, reflection: [any MTLBinding], name: String, arguments: [String: Pass.Argument], grid statedGrid: Pass.Grid?
    ) throws(DomainError<MetalPipelineReason>) -> PreparedPass {
        let _: Void =
            switch pipeline.device {
            case let actual where actual === device: ()
            default: throw .init(subject: name, reason: .invalidPassUsage("Compute pipeline belongs to another Metal device"))
            }
        try ReflectedArguments.validateNames(arguments, reflected: reflection, label: name)
        let bound = try ReflectedArguments(reflection, arguments: arguments, stages: .dispatch, label: name, device: device)
        let grid: Pass.Grid
        switch statedGrid {
        case let stated?: grid = stated
        case nil:
            let output = reflection.lazy.filter { $0.isUsed && $0.type == .texture && $0.access != .readOnly }.min { lhs, rhs in lhs.index < rhs.index }
            switch output.flatMap({ arguments[$0.name] }) {
            case .texture(let texture): grid = .threads(MTLSize(width: texture.width, height: texture.height, depth: texture.textureType == .type3D ? texture.depth : texture.arrayLength))
            default: throw .init(subject: name, reason: .invalidPassUsage("Specify a grid when the shader has no writable texture"))
            }
        }
        let dispatch = try resolve(grid, for: pipeline, label: name)
        let dynamicMemory = bound.threadgroupMemory.reduce(pipeline.staticThreadgroupMemoryLength) { total, binding in total + binding.length }
        return switch dynamicMemory {
        case 0...device.maxThreadgroupMemoryLength: .dispatch(Dispatch(name: name, pipeline: pipeline, arguments: bound, grid: dispatch))
        default: throw .init(subject: name, reason: .invalidPassUsage("Threadgroup memory exceeds the device limit"))
        }
    }

    private static func reflected(_ bindings: [any MTLBinding]?, label: String) throws(DomainError<MetalPipelineReason>) -> [any MTLBinding] {
        switch bindings {
        case let bindings?: bindings
        case nil: throw .init(subject: label, reason: .invalidPassUsage("Shader pipeline did not provide binding reflection"))
        }
    }

    private func resolve(_ grid: Pass.Grid, for pipeline: any MTLComputePipelineState, label: String) throws(DomainError<MetalPipelineReason>) -> Dispatch.Grid {
        let limit = device.maxThreadsPerThreadgroup
        let maximum = pipeline.maxTotalThreadsPerThreadgroup
        let required = pipeline.requiredThreadsPerThreadgroup
        let requiresGroup = Self.positive(required)
        let (extent, group, dispatch): (MTLSize, MTLSize, Dispatch.Grid)
        switch grid {
        case .threads(let threads, let stated):
            let width = min(pipeline.threadExecutionWidth, maximum, limit.width)
            let height = min(threads.height, maximum / max(width, 1), limit.height)
            let defaultGroup = requiresGroup ? required : MTLSize(width: width, height: height, depth: 1)
            let groupSize = stated ?? defaultGroup
            (extent, group, dispatch) = (threads, groupSize, .threads(threads, groupSize))
        case .threadgroups(let groups, let threads): (extent, group, dispatch) = (groups, threads, .threadgroups(groups, threads))
        }
        guard Self.positive(extent), Self.validGroup(group, total: maximum, limit: limit),
            !requiresGroup || (group.width, group.height, group.depth) == (required.width, required.height, required.depth)
        else { throw .init(subject: label, reason: .invalidPassUsage("Invalid dispatch grid or threadgroup size")) }
        return dispatch
    }

    private static func positive(_ size: MTLSize) -> Bool { size.width > 0 && size.height > 0 && size.depth > 0 }

    private static func validGroup(_ size: MTLSize, total: Int, limit: MTLSize) -> Bool {
        positive(size) && size.width <= limit.width && size.height <= limit.height && size.depth <= limit.depth && size.width <= total / size.height / size.depth
    }
}
