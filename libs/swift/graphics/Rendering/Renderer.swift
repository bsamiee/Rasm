internal import Algorithms
internal import Concurrency
internal import Encoding
public import Foundation
@unsafe @preconcurrency public import Metal
@unsafe @preconcurrency internal import MetalFX
public import QuartzCore
internal import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

private struct Dispatch: Sendable {
    let name: String
    let pipeline: any MTLComputePipelineState
    let arguments: ReflectedArguments
    let grid: Pass.Grid
    let group: MTLSize

    var usages: [PassResourceUsage] { arguments.usages }

    func encode(table: (any MTL4ArgumentTable)?, into scope: inout ComputePassScope) {
        scope.setComputePipelineState(pipeline)
        scope.setArgumentTable(table)
        arguments.threadgroupMemory.forEach { binding in scope.setThreadgroupMemoryLength(binding.length, atIndex: binding.index) }
        switch grid {
        case .threads(let threads, _): scope.dispatchThreads(threads, threadsPerThreadgroup: group)
        case .threadgroups(let groups, _): scope.dispatchThreadgroups(groups, threadsPerThreadgroup: group)
        }
    }
}

private struct PreparedRenderCommand: Sendable {
    enum Invocation: Sendable {
        case draw(Pass.Draw)
        case mesh(Pass.MeshGrid, meshThreads: MTLSize, objectThreads: MTLSize)
    }

    let pipeline: any MTLRenderPipelineState
    let depthStencil: (any MTLDepthStencilState)?
    let invocation: Invocation
    let arguments: [(stage: Pass.RenderCommand.Stage, bindings: ReflectedArguments)]

    func encode(tables: [(any MTL4ArgumentTable)?], label: String, into scope: inout RenderPassScope) throws(MetalPipelineError) {
        let usages = arguments.flatMap { $0.bindings.usages }
        scope.setRenderPipelineState(pipeline)
        scope.setDepthStencilState(depthStencil)
        zip(arguments, tables).forEach { argument, table in scope.setArgumentTable(table, atStages: argument.stage.stages.table) }
        switch invocation {
        case .draw(.primitives(let primitive, let count, let start, let instances, let baseInstance)):
            try scope.prepareDraw(usages)
            scope.drawPrimitives(primitiveType: primitive, vertexStart: start, vertexCount: count, instanceCount: instances, baseInstance: baseInstance)
        case .draw(.indexed(let primitive, let type, let buffer, let indices, let instances, let baseVertex, let baseInstance)):
            try scope.drawIndexedPrimitives(
                primitiveType: primitive, indexType: type, indexBuffer: buffer, indices: indices, instanceCount: instances, baseVertex: baseVertex, baseInstance: baseInstance, usages: usages)
        case .draw(.indirect(let primitive, let buffer, let offset)): try scope.drawPrimitives(primitiveType: primitive, indirectBuffer: buffer, indirectOffset: offset, usages: usages)
        case .draw(.indexedIndirect(let primitive, let type, let buffer, let indices, let indirect, let offset)):
            try scope.drawIndexedPrimitives(primitiveType: primitive, indexType: type, indexBuffer: buffer, indices: indices, indirectBuffer: indirect, indirectOffset: offset, usages: usages)
        case .mesh(let grid, let meshThreads, let objectThreads):
            let memory = arguments.first { $0.stage == .object }?.bindings.threadgroupMemory ?? []
            memory.forEach { scope.encoder.setObjectThreadgroupMemoryLength($0.length, index: $0.index) }
            switch grid {
            case .threads(let threads):
                try scope.prepareDraw(usages)
                scope.encoder.drawMeshThreads(threadsPerGrid: threads, threadsPerObjectThreadgroup: objectThreads, threadsPerMeshThreadgroup: meshThreads)
            case .threadgroups(let groups):
                try scope.prepareDraw(usages)
                scope.encoder.drawMeshThreadgroups(threadgroupsPerGrid: groups, threadsPerObjectThreadgroup: objectThreads, threadsPerMeshThreadgroup: meshThreads)
            case .indirect(let buffer, let offset):
                let range = try PassResourceUsage(
                    buffer: buffer, offset: offset, length: MemoryLayout<MTLDispatchThreadgroupsIndirectArguments>.size, access: .read(stages: [.object, .mesh]), label: label,
                    alignment: MemoryLayout<MTLDispatchThreadgroupsIndirectArguments>.alignment)
                try scope.prepareDraw(usages + [range])
                scope.encoder.drawMeshThreadgroups(indirectBuffer: buffer.gpuAddress + UInt64(offset), threadsPerObjectThreadgroup: objectThreads, threadsPerMeshThreadgroup: meshThreads)
            }
        }
    }
}

private struct VectorRasterPass: Sendable {
    let render: Pass.Render
    let attachments: RenderAttachments
    let windingPipeline: any MTLRenderPipelineState
    let resolvePipeline: any MTLRenderPipelineState
    let geometry: VectorGeometryBuffers
    let primitiveCount: Int

    func encode(into graph: inout PassGraph) throws(MetalPipelineError) {
        let vertex = try graph.argumentTable(buffers: [.buffer(geometry.uniforms), .buffer(geometry.primitives)])
        let windingArguments = try graph.argumentTable(buffers: [.address(0), .buffer(geometry.primitives), .buffer(geometry.molecules)])
        let resolveArguments = try graph.argumentTable(buffers: [
            .address(0), .buffer(geometry.primitives), .buffer(geometry.molecules), .address(0), .address(0), .buffer(geometry.clipSpans), .buffer(geometry.clips)
        ])
        let usages = [geometry.uniforms, geometry.primitives, geometry.molecules, geometry.clipSpans, geometry.clips].map { buffer in
            PassResourceUsage(resource: buffer, access: .read(stages: [.vertex, .fragment]))
        }
        try render.descriptor.withLock { descriptor throws(MetalPipelineError) in
            try graph.renderPass(descriptor: descriptor, label: render.label, outputs: attachments.usages, usages: usages) { scope in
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
}

private enum PreparedPass: Sendable {
    case dispatch(Dispatch)
    case render(Pass.Render, RenderAttachments, [PreparedRenderCommand])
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
        case .render(let render, _, _): render.label
        case .copy: "Texture copy"
        case .spatial: "MetalFX spatial"
        case .temporal: "MetalFX temporal"
        case .model(let name, _, _): name
        case .vector: "Vector resolve"
        case .vectorRaster(let raster): raster.render.label
        case .native(let label, _, _): label
        }
    }

    enum Encoding: Equatable { case compute, standalone }

    var encoding: Encoding { dispatch == nil ? .standalone : .compute }

    var dispatch: Dispatch? {
        switch self {
        case .dispatch(let dispatch): dispatch
        default: nil
        }
    }

    func encode(into graph: inout PassGraph) throws(MetalPipelineError) {
        switch self {
        case .dispatch(let dispatch):
            let table = try dispatch.arguments.makeTable(in: &graph)
            try graph.computePass(label: dispatch.name, usages: dispatch.usages) { scope in dispatch.encode(table: table, into: &scope) }
        case .render(let render, let attachments, let commands):
            let tables = try commands.map { command throws(MetalPipelineError) in try command.arguments.map { argument throws(MetalPipelineError) in try argument.bindings.makeTable(in: &graph) } }
            try render.descriptor.withLock { descriptor throws(MetalPipelineError) in
                try graph.renderPass(descriptor: descriptor, label: render.label, outputs: attachments.usages) { scope throws(MetalPipelineError) in
                    _ = try zip(commands, tables).map { command, tables throws(MetalPipelineError) in try command.encode(tables: tables, label: render.label, into: &scope) }
                }
            }
        case .copy(let source, let target): try graph.computePass(label: "Texture copy") { scope in scope.copy(from: source, to: target) }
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
            let usages = buffers.resolveBuffers.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) } + [PassResourceUsage(resource: target, access: .write(stages: .dispatch))]
            try graph.computePass(label: "Vector resolve", usages: usages) { scope in
                scope.setComputePipelineState(pipeline)
                scope.setArgumentTable(table)
                let width = pipeline.threadExecutionWidth
                let height = min(buffers.viewportSize.height, pipeline.maxTotalThreadsPerThreadgroup / width)
                scope.dispatchThreads(buffers.viewportSize, threadsPerThreadgroup: MTLSize(width: width, height: height, depth: 1))
            }
        case .vectorRaster(let raster): try raster.encode(into: &graph)
        case .native(let label, let usages, let body):
            try graph.computePass(label: label, usages: usages) { scope throws(MetalPipelineError) in try MetalPipelineError.catching(subject: label) { try body(&scope) } }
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
        get throws(MetalPipelineError) {
            switch defaultDevice {
            case let device?: try shared(for: device)
            case nil: throw .init(subject: "Renderer", reason: .resourceCreationFailed("System Metal device"))
            }
        }
    }

    public static func shared(for device: any MTLDevice) throws(MetalPipelineError) -> Renderer {
        try renderers.withLock { renderers throws(MetalPipelineError) in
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

    public init(device: any MTLDevice, depth: RingDepth = .triple, pipelineArchive: URL? = nil) throws(MetalPipelineError) {
        self.device = device
        self.pipelineArchive = pipelineArchive
        vectorPreparation = VectorPreparation(device: device)
        offscreen = try FrameRing(device: device, depth: depth, label: "Rendering.Offscreen")
    }

    public func pipelineLibrary(bundle: Bundle? = nil) throws(MetalPipelineError) -> PipelineLibrary {
        let key = (bundle ?? .module).bundleURL
        return try libraries.withLock { libraries throws(MetalPipelineError) in
            switch libraries[key] {
            case let library?: return library
            case nil:
                let archiveURL = key == Bundle.module.bundleURL ? pipelineArchive : nil
                let lookup: [any MTL4Archive] =
                    switch archiveURL {
                    case let url? where FileManager.default.fileExists(atPath: url.path(percentEncoded: false)):
                        [
                            try MetalPipelineError.catching(subject: url.lastPathComponent, as: { (error: any Error) in .archiveSerializationFailed(error as NSError) }) {
                                try device.makeArchive(url: url)
                            }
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

    private func pipelineLibrary(_ source: Pass.Library?, bundle: Bundle?) throws(MetalPipelineError) -> PipelineLibrary {
        switch source {
        case .rendering: try pipelineLibrary()
        case .bundle(let owner): try pipelineLibrary(bundle: owner)
        case .pipeline(let library) where library.device === device: library
        case .pipeline: throw .init(subject: "Renderer", reason: .invalidPassUsage("Shader library belongs to another Metal device"))
        case nil: try pipelineLibrary(bundle: bundle)
        }
    }

    public func flushPipelineArchive() async throws(MetalPipelineError) {
        switch pipelineArchive {
        case let url?: try await pipelineLibrary().serializeArchive(to: url)
        case nil: ()
        }
    }

    public func run(_ passes: [Pass], bundle: Bundle? = nil, measurePasses: Bool = false) async throws(MetalPipelineError) -> GPUCommitMetrics {
        let ticket = try await submit(passes, bundle: bundle, measurePasses: measurePasses)
        return try await ticket.completion()
    }

    public func run(bundle: Bundle? = nil, measurePasses: Bool = false, @PassBuilder _ passes: () throws -> [Pass]) async throws(MetalPipelineError) -> GPUCommitMetrics {
        let program = try MetalPipelineError.catching(passes)
        return try await run(program, bundle: bundle, measurePasses: measurePasses)
    }

    public func frame(for target: any MTLTexture, at time: Double, on ring: FrameRing? = nil) -> Frame { Frame(target: target, time: time, history: (ring ?? offscreen).history) }

    public func render(into target: any MTLTexture, at time: Double, bundle: Bundle? = nil, @PassBuilder _ passes: (Frame) throws -> [Pass]) async throws(MetalPipelineError) -> GPUCommitMetrics {
        let frame = frame(for: target, at: time)
        let program = try MetalPipelineError.catching { try passes(frame) }
        return try await run(program, bundle: bundle)
    }

    public func buildAccelerationStructure(
        _ descriptor: sending MTL4AccelerationStructureDescriptor, reading resources: [any MTLResource], after producers: [GPUSubmission] = [], waitingFor: [QueueEventWait] = []
    ) async throws(MetalPipelineError) -> any MTLAccelerationStructure {
        let label = "Acceleration structure build"
        let sizes: MTLAccelerationStructureSizes
        switch (device.supportsRaytracing, resources.allSatisfy { $0.device === device }) {
        case (false, _): throw .init(subject: label, reason: .invalidPassUsage("Ray tracing is unavailable on this device"))
        case (true, false): throw .init(subject: label, reason: .invalidPassUsage("Build inputs belong to another Metal device"))
        case (true, true): sizes = device.accelerationStructureSizes(descriptor: descriptor)
        }
        let structure: any MTLAccelerationStructure =
            switch sizes.accelerationStructureSize {
            case ...0: throw .init(subject: label, reason: .invalidPassUsage("Invalid acceleration structure descriptor"))
            default:
                switch device.makeAccelerationStructure(size: sizes.accelerationStructureSize) {
                case let structure?: structure
                case nil: throw .init(subject: label, reason: .resourceCreationFailed("MTLAccelerationStructure"))
                }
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
        let ticket = try await offscreen.submit(label: label, after: producers, waitingFor: waitingFor) { graph throws(MetalPipelineError) in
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
        after producers: [GPUSubmission] = [], waitingFor: [QueueEventWait] = [], signaling: [QueueEventSignal] = [], measurePasses: Bool = false
    ) async throws(MetalPipelineError) -> GPUSubmission {
        try await submit(
            passes, on: ring, bundle: bundle, drawable: drawable, presentation: presentation, label: label, after: producers, waitingFor: waitingFor, signaling: signaling,
            measurePasses: measurePasses, validate: {})
    }

    package func submit(
        _ passes: [Pass], on ring: FrameRing? = nil, bundle: Bundle? = nil, drawable: (any CAMetalDrawable)? = nil, presentation: DrawablePresentation = .immediate, label: String? = nil,
        after producers: [GPUSubmission] = [], waitingFor: [QueueEventWait] = [], signaling: [QueueEventSignal] = [], measurePasses: Bool = false,
        validate: @Sendable () throws(MetalPipelineError) -> Void
    ) async throws(MetalPipelineError) -> GPUSubmission {
        let ring = ring ?? offscreen
        try PassGraph.require(ring.device === device, subject: label ?? "Renderer", message: "Frame queue belongs to another Metal device")
        try await GPUSubmission.awaitSuccess(of: producers)
        try validate()
        let ordered: [PreparedPass]
        switch passes.count {
        case 0: ordered = []
        case 1: ordered = [try await prepare(passes[0].operation, ring: ring, bundle: bundle)]
        default:
            let prepared = await passes.concurrentMap { [self] pass in await Result { () async throws(MetalPipelineError) in try await prepare(pass.operation, ring: ring, bundle: bundle) } }
            ordered = try prepared.map { outcome throws(MetalPipelineError) in try outcome.get() }
        }
        let measurements = measurePasses && !ordered.isEmpty ? try PassMeasurements(labels: ordered.map(\.label), device: device) : nil
        return try await ring.submit(drawable: drawable, presentation: presentation, label: label, waitingFor: waitingFor, signaling: signaling, validate: validate) {
            graph throws(MetalPipelineError) in
            switch measurements {
            case let measurements?:
                graph.measurements = measurements
                _ = try ordered.enumerated().map { index, pass throws(MetalPipelineError) in
                    graph.writeTimestamp(counterHeap: measurements.heap, index: index * 2)
                    try pass.encode(into: &graph)
                    graph.writeTimestamp(counterHeap: measurements.heap, index: index * 2 + 1)
                }
            case nil:
                _ = try ordered.chunked(on: \.encoding).map { encoding, passes throws(MetalPipelineError) in
                    switch encoding {
                    case .compute: try Self.encode(passes.compactMap(\.dispatch), into: &graph)
                    case .standalone: _ = try passes.map { pass throws(MetalPipelineError) in try pass.encode(into: &graph) }
                    }
                }
            }
        }
    }

    private static func encode(_ dispatches: [Dispatch], into graph: inout PassGraph) throws(MetalPipelineError) {
        let tables = try dispatches.map { dispatch throws(MetalPipelineError) in try dispatch.arguments.makeTable(in: &graph) }
        try graph.computePass(label: dispatches.first?.name) { scope in
            zip(dispatches, tables).forEach { dispatch, table in scope.encode(accessing: dispatch.usages) { encoder in dispatch.encode(table: table, into: &encoder) } }
        }
    }

    private func prepare(_ operation: Pass.Operation, ring: FrameRing, bundle: Bundle?) async throws(MetalPipelineError) -> PreparedPass {
        try MetalPipelineError.catching(subject: "Renderer", as: { (_: any Error) in .cancelled }, Task.checkCancellation)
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
        case .render(let render, let commands):
            let attachments = try render.descriptor.withLock { descriptor throws(MetalPipelineError) in try RenderAttachments(descriptor, device: device, label: render.label) }
            let prepared: [PreparedRenderCommand] =
                switch commands.count {
                case 0: []
                case 1: [try await prepareRender(commands[0], attachments: attachments, label: render.label, bundle: bundle)]
                default:
                    try await commands.concurrentMap { [self] command async throws(MetalPipelineError) in
                        try await prepareRender(command, attachments: attachments, label: render.label, bundle: bundle)
                    }
                }
            return .render(render, attachments, prepared)
        case .copy(let source, let target):
            switch source {
            case let source where source.device === device && source.canCopy(to: target): return .copy(source: source, target: target)
            default: throw .init(subject: "Texture copy", reason: .invalidPassUsage("Copy textures must be distinct and have matching device, format and layout"))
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
            switch dimensions.first(where: { actual[$0.key] != $0.value }) {
            case nil: ()
            case .some: throw .init(subject: name, reason: .invalidPassUsage("Explicit model shapes must match the tensors at those input slots"))
            }
            let specialized = Dictionary(uniqueKeysWithValues: inputShapes.filter { $0.reflected != $0.actual }.map { ($0.index, $0.actual) })
            let effective = specialized.merging(dimensions) { _, stated in stated }
            let pipeline = effective == dimensions ? baseline : try await library.machineLearningPipeline(functionName: name, inputDimensions: effective)
            let reflection = try Self.reflected(pipeline.reflection?.bindings, label: name)
            let bound = try ReflectedArguments(reflection, arguments: arguments, stages: .machineLearning, label: name, device: device)
            return .model(name: name, pipeline: pipeline, arguments: bound)
        case .vector(let scene, let target):
            try PassGraph.require(
                target.device === device && target.textureType == .type2D && target.width == scene.viewportWidth && target.height == scene.viewportHeight, subject: "Vector resolve",
                message: "Vector resolve requires a 2D texture with the scene extent on this device")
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

    private func prepareRender(_ command: Pass.RenderCommand, attachments: RenderAttachments, label: String, bundle: Bundle?) async throws(MetalPipelineError) -> PreparedRenderCommand {
        let pipeline: any MTLRenderPipelineState
        let invocation: PreparedRenderCommand.Invocation
        let stages: [Pass.RenderCommand.Stage]
        switch command.invocation {
        case .draw(let shader, let geometry):
            switch geometry {
            case .primitives(_, let count, let start, let instances, let baseInstance):
                try PassGraph.require(
                    start >= 0 && count >= 0 && count <= Int.max - start && baseInstance >= 0 && instances >= 0 && instances <= Int.max - baseInstance, subject: label,
                    message: "Invalid vertex or instance range")
            case .indexed(_, _, _, _, let instances, _, let baseInstance):
                try PassGraph.require(baseInstance >= 0 && instances >= 0 && instances <= Int.max - baseInstance, subject: label, message: "Invalid instance range")
            case .indirect, .indexedIndirect: ()
            }
            pipeline =
                switch shader {
                case .compiled(let state): state
                case .functions(let vertex, let fragment, let source, let constants, let vertexConstants, let blendModes, let writeMasks):
                    try await pipelineLibrary(source, bundle: bundle).renderPipeline(
                        vertexFunction: vertex, fragmentFunction: fragment, colorPixelFormats: attachments.colorFormats, blendModes: blendModes, rasterSampleCount: attachments.sampleCount,
                        writeMasks: writeMasks, functionConstants: constants, vertexConstants: vertexConstants, reflection: Self.reflection)
                }
            invocation = .draw(geometry)
            stages = [.vertex, .fragment]
        case .mesh(let state, let grid, let meshThreads, let configuredObjectThreads):
            let limit = device.maxThreadsPerThreadgroup
            let requiredObject = state.requiredThreadsPerObjectThreadgroup
            let requiredMesh = state.requiredThreadsPerMeshThreadgroup
            let objectThreads = configuredObjectThreads ?? (Self.positive(requiredObject) ? requiredObject : MTLSize(width: 1, height: 1, depth: 1))
            let objectMatches =
                !Self.positive(requiredObject) || (objectThreads.width, objectThreads.height, objectThreads.depth) == (requiredObject.width, requiredObject.height, requiredObject.depth)
            let meshMatches = !Self.positive(requiredMesh) || (meshThreads.width, meshThreads.height, meshThreads.depth) == (requiredMesh.width, requiredMesh.height, requiredMesh.depth)
            let validGrid: Bool =
                switch grid {
                case .threads(let threads), .threadgroups(let threads): Self.positive(threads)
                case .indirect: true
                }
            try PassGraph.require(
                validGrid && objectMatches && meshMatches && Self.validGroup(objectThreads, total: max(state.maxTotalThreadsPerObjectThreadgroup, 1), limit: limit)
                    && Self.validGroup(meshThreads, total: state.maxTotalThreadsPerMeshThreadgroup, limit: limit), subject: label, message: "Invalid mesh grid or threadgroup dimensions")
            pipeline = state
            invocation = .mesh(grid, meshThreads: meshThreads, objectThreads: objectThreads)
            stages = [.object, .mesh, .fragment]
        }
        try PassGraph.require(pipeline.device === device, subject: label, message: "Render pipeline belongs to another Metal device")
        try PassGraph.require(command.depthStencil.map { $0.device === device } ?? true, subject: label, message: "Depth/stencil state belongs to another Metal device")
        guard let reflection = pipeline.reflection else { throw .init(subject: label, reason: .invalidPassUsage("Shader pipeline did not provide binding reflection")) }
        let reflected = stages.map { (stage: $0, bindings: $0.bindings(in: reflection)) }
        try ReflectedArguments.validateNames(command.sharedArguments, reflected: reflected.flatMap(\.bindings), label: label)
        let arguments = try reflected.map { stage, bindings throws(MetalPipelineError) in
            let bound = try ReflectedArguments(bindings, arguments: command.sharedArguments, stages: stage.stages.hazards, label: label, device: device, overriding: command.stageArguments[stage])
            return (stage: stage, bindings: bound)
        }
        let usages = arguments.flatMap { $0.bindings.usages }
        try PassResourceUsage.validateTextureBindings(usages, label: label)
        try PassGraph.require(
            !StorageIdentity.overlaps(attachments.usages.flatMap(\.storageRegions), usages.flatMap(\.storageRegions)), subject: label, message: "Draw resources overlap a render attachment")
        let memoryLimit = device.maxThreadgroupMemoryLength
        let objectMemory = arguments.first { $0.stage == .object }?.bindings.threadgroupMemory ?? []
        let allocated = objectMemory.reduce(0) { total, binding in binding.length <= memoryLimit - total ? total + binding.length : memoryLimit + 1 }
        try PassGraph.require(allocated <= memoryLimit, subject: label, message: "Object threadgroup memory exceeds the device limit")
        return PreparedRenderCommand(pipeline: pipeline, depthStencil: command.depthStencil, invocation: invocation, arguments: arguments)
    }

    private func prepareVectorRaster(scene: VectorSceneData, target: any MTLTexture, library: PipelineLibrary) async throws(MetalPipelineError) -> VectorRasterPass {
        let label = "Vector raster"
        let winding = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: target.width, height: target.height, mipmapped: false)
        winding.storageMode = .memoryless
        winding.usage = .renderTarget
        let windingTexture: any MTLTexture =
            switch device.makeTexture(descriptor: winding) {
            case let texture?: texture
            case nil: throw .init(subject: label, reason: .resourceCreationFailed("Winding attachment"))
            }
        let background = scene.backgroundColor
        let descriptor = Pass.Render.color(
            target, load: .clear, clear: MTLClearColorMake(Double(background.x * background.w), Double(background.y * background.w), Double(background.z * background.w), Double(background.w)))
        descriptor.colorAttachments[1]?.texture = windingTexture
        descriptor.colorAttachments[1]?.loadAction = .clear
        descriptor.colorAttachments[1]?.storeAction = .dontCare
        let attachments = try RenderAttachments(descriptor, device: device, label: label)
        let render = Pass.Render(descriptor: descriptor, label: label)
        async let windingPipeline = Result { () async throws(MetalPipelineError) in
            try await library.renderPipeline(
                vertexFunction: "vector_quad_vertex", fragmentFunction: "vector_winding_fragment", colorPixelFormats: attachments.colorFormats, rasterSampleCount: attachments.sampleCount,
                writeMasks: [[], .all])
        }
        async let resolve = Result { () async throws(MetalPipelineError) in
            try await library.renderPipeline(
                vertexFunction: "vector_quad_vertex", fragmentFunction: "vector_resolve_fragment", colorPixelFormats: attachments.colorFormats, rasterSampleCount: attachments.sampleCount)
        }
        async let geometry = Result { () async throws(MetalPipelineError) in try await vectorPreparation.raster(for: scene) }
        return VectorRasterPass(
            render: render, attachments: attachments, windingPipeline: try await windingPipeline.get(), resolvePipeline: try await resolve.get(), geometry: try await geometry.get(),
            primitiveCount: scene.primitives.count)
    }

    private func prepareDispatch(
        _ pipeline: any MTLComputePipelineState, reflection: [any MTLBinding], name: String, arguments: [String: Pass.Argument], grid statedGrid: Pass.Grid?
    ) throws(MetalPipelineError) -> PreparedPass {
        try PassGraph.require(pipeline.device === device, subject: name, message: "Compute pipeline belongs to another Metal device")
        try ReflectedArguments.validateNames(arguments, reflected: reflection, label: name)
        let bound = try ReflectedArguments(reflection, arguments: arguments, stages: .dispatch, label: name, device: device)
        try PassResourceUsage.validateTextureBindings(bound.usages, label: name)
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
        let group = try Self.threadgroupSize(for: grid, pipeline: pipeline, label: name)
        let memoryLimit = device.maxThreadgroupMemoryLength
        let dynamicMemory = bound.threadgroupMemory.reduce(pipeline.staticThreadgroupMemoryLength) { total, binding in binding.length <= memoryLimit - total ? total + binding.length : memoryLimit + 1
        }
        return switch dynamicMemory {
        case 0...memoryLimit: .dispatch(Dispatch(name: name, pipeline: pipeline, arguments: bound, grid: grid, group: group))
        default: throw .init(subject: name, reason: .invalidPassUsage("Threadgroup memory exceeds the device limit"))
        }
    }

    private static func reflected(_ bindings: [any MTLBinding]?, label: String) throws(MetalPipelineError) -> [any MTLBinding] {
        switch bindings {
        case let bindings?: bindings
        case nil: throw .init(subject: label, reason: .invalidPassUsage("Shader pipeline did not provide binding reflection"))
        }
    }

    package static func threadgroupSize(for grid: Pass.Grid, pipeline: any MTLComputePipelineState, label: String) throws(MetalPipelineError) -> MTLSize {
        let limit = pipeline.device.maxThreadsPerThreadgroup
        let maximum = pipeline.maxTotalThreadsPerThreadgroup
        let required = pipeline.requiredThreadsPerThreadgroup
        let requiresGroup = positive(required)
        let (extent, group): (MTLSize, MTLSize)
        switch grid {
        case .threads(let threads, let stated):
            let width = min(pipeline.threadExecutionWidth, maximum, limit.width)
            let height = min(threads.height, maximum / max(width, 1), limit.height)
            extent = threads
            group = stated ?? (requiresGroup ? required : MTLSize(width: width, height: height, depth: 1))
        case .threadgroups(let groups, let threads): (extent, group) = (groups, threads)
        }
        let matches = !requiresGroup || (group.width, group.height, group.depth) == (required.width, required.height, required.depth)
        return switch group {
        case let group where matches && positive(extent) && validGroup(group, total: maximum, limit: limit): group
        default: throw .init(subject: label, reason: .invalidPassUsage("Invalid dispatch grid or threadgroup size"))
        }
    }

    private static func positive(_ size: MTLSize) -> Bool { size.width > 0 && size.height > 0 && size.depth > 0 }

    private static func validGroup(_ size: MTLSize, total: Int, limit: MTLSize) -> Bool {
        positive(size) && size.width <= limit.width && size.height <= limit.height && size.depth <= limit.depth && size.width <= total / size.height / size.depth
    }
}
