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
    let indirectUsage: PassResourceUsage?

    var usages: [PassResourceUsage] { arguments.usages + [indirectUsage].compactMap(\.self) }

    func encode(table: (any MTL4ArgumentTable)?, into scope: inout ComputePassScope) {
        scope.setComputePipelineState(pipeline)
        scope.setArgumentTable(table)
        arguments.threadgroupMemory.forEach { binding in scope.setThreadgroupMemoryLength(binding.length, atIndex: binding.index) }
        switch grid {
        case .threads(let threads, _): scope.dispatchThreads(threads, threadsPerThreadgroup: group)
        case .threadgroups(let groups, _): scope.dispatchThreadgroups(groups, threadsPerThreadgroup: group)
        case .indirect(let buffer, let offset): scope.encoder.dispatchThreads(indirectBuffer: buffer.gpuAddress + UInt64(offset))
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

    func encode(tables: [(any MTL4ArgumentTable)?], into scope: inout RenderPassScope) throws(RenderingError) {
        let usages = arguments.flatMap(\.bindings.usages)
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
                    buffer: buffer, offset: offset, length: MemoryLayout<MTLDispatchThreadgroupsIndirectArguments>.size, access: .read(stages: [.object, .mesh]),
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

    func encode(into graph: inout PassGraph) throws(RenderingError) {
        let vertex = try graph.argumentTable(buffers: [.buffer(geometry.uniforms), .buffer(geometry.primitives)])
        let windingArguments = try graph.argumentTable(buffers: [.address(0), .buffer(geometry.primitives), .buffer(geometry.molecules)])
        let resolveArguments = try graph.argumentTable(buffers: [
            .address(0), .buffer(geometry.primitives), .buffer(geometry.molecules), .address(0), .address(0), .buffer(geometry.clipSpans), .buffer(geometry.clips)
        ])
        let usages = [geometry.uniforms, geometry.primitives, geometry.molecules, geometry.clipSpans, geometry.clips].map { buffer in
            PassResourceUsage(resource: buffer, access: .read(stages: [.vertex, .fragment]))
        }
        try render.descriptor.withLock { descriptor throws(RenderingError) in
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
    case copyBuffer(source: any MTLBuffer, sourceOffset: Int, target: any MTLBuffer, targetOffset: Int, size: Int)
    case fill(buffer: any MTLBuffer, range: Range<Int>, value: UInt8)
    case spatial(source: any MTLTexture, target: any MTLTexture, scaler: any MTL4FXSpatialScaler)
    case temporal(TemporalUpscaler.Frame, TemporalUpscaler)
    case model(name: String, pipeline: any MTL4MachineLearningPipelineState, arguments: ReflectedArguments)
    case vector(pipeline: any MTLComputePipelineState, buffers: VectorSceneBuffers, target: any MTLTexture)
    case vectorRaster(VectorRasterPass)
    case native(label: String, usages: [PassResourceUsage], body: @Sendable (inout ComputePassScope) throws(RenderingError) -> Void)

    var label: String {
        switch self {
        case .dispatch(let dispatch): dispatch.name
        case .render(let render, _, _): render.label
        case .copy: "Texture copy"
        case .copyBuffer: "Buffer copy"
        case .fill: "Buffer fill"
        case .spatial: "MetalFX spatial"
        case .temporal: "MetalFX temporal"
        case .model(let name, _, _): name
        case .vector: "Vector resolve"
        case .vectorRaster(let raster): raster.render.label
        case .native(let label, _, _): label
        }
    }

    enum Encoding: Equatable {
        case compute
        case standalone
    }

    var encoding: Encoding {
        switch self {
        case .dispatch, .copy, .copyBuffer, .fill: .compute
        case .render, .spatial, .temporal, .model, .vector, .vectorRaster, .native: .standalone
        }
    }

    func encode(into graph: inout PassGraph) throws(RenderingError) {
        switch self {
        case .dispatch(let dispatch):
            let table = try dispatch.arguments.makeTable(in: &graph)
            try graph.computePass(label: dispatch.name, usages: dispatch.usages) { scope in dispatch.encode(table: table, into: &scope) }
        case .render(let render, let attachments, let commands):
            let tables = try commands.map { command throws(RenderingError) in try command.arguments.map { argument throws(RenderingError) in try argument.bindings.makeTable(in: &graph) } }
            try render.descriptor.withLock { descriptor throws(RenderingError) in
                try graph.renderPass(descriptor: descriptor, label: render.label, outputs: attachments.usages) { scope throws(RenderingError) in
                    try traverse(Array(zip(commands, tables))[...]) { command, tables throws(RenderingError) in try command.encode(tables: tables, into: &scope) }
                }
            }
        case .copy(let source, let target): try graph.computePass(label: "Texture copy") { scope in scope.copy(from: source, to: target) }
        case .copyBuffer(let source, let sourceOffset, let target, let targetOffset, let size):
            try graph.computePass(label: "Buffer copy") { scope in scope.copy(from: source, sourceOffset: sourceOffset, to: target, destinationOffset: targetOffset, size: size) }
        case .fill(let buffer, let range, let value): try graph.computePass(label: "Buffer fill") { scope in scope.fill(buffer: buffer, range: range, value: value) }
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
        case .native(let label, let usages, let body): try graph.computePass(label: label, usages: usages, body)
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class Renderer: Sendable {
    private static let renderers = Mutex<[ObjectIdentifier: Renderer]>([:])
    private static let defaultDevice = MTLCreateSystemDefaultDevice()
    private static let reflection = PipelineLibrary.bindingReflection

    public let device: any MTLDevice
    package let offscreen: FrameRing
    let imageContexts = Mutex<[Bool: ImageResources]>([:])
    private let libraries = Mutex<[URL: PipelineLibrary]>([:])
    private let pipelineArchive: URL?
    private let vectorPreparation: VectorPreparation

    public static var shared: Renderer {
        get throws(RenderingError) {
            switch defaultDevice {
            case let device?: try shared(for: device)
            case nil: throw .init(.unavailable(.device))
            }
        }
    }

    public static func shared(for device: any MTLDevice) throws(RenderingError) -> Renderer {
        try renderers.withLock { renderers throws(RenderingError) in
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

    public init(device: any MTLDevice, depth: RingDepth = .triple, pipelineArchive: URL? = nil) throws(RenderingError) {
        self.device = device
        self.pipelineArchive = pipelineArchive
        vectorPreparation = VectorPreparation(device: device)
        offscreen = try FrameRing(device: device, depth: depth, label: "Rendering.Offscreen")
    }

    public func pipelineLibrary(bundle: Bundle? = nil) throws(RenderingError) -> PipelineLibrary {
        let key = (bundle ?? .module).bundleURL
        return try libraries.withLock { libraries throws(RenderingError) in
            switch libraries[key] {
            case let library?: return library
            case nil:
                let archiveURL = key == Bundle.module.bundleURL ? pipelineArchive : nil
                let lookup: [any MTL4Archive] =
                    switch archiveURL {
                    case let url? where FileManager.default.fileExists(atPath: url.path(percentEncoded: false)):
                        [try RenderingError.bridging(as: { error in .archiveSerializationFailed(url, error) }) { try device.makeArchive(url: url) }]
                    default: []
                    }
                let library = try PipelineLibrary(
                    device: device, library: PipelineLibrary.loadEffectsLibrary(device: device, bundle: bundle), captureBinariesForArchive: archiveURL != nil, lookupArchives: lookup)
                libraries[key] = library
                return library
            }
        }
    }

    private func pipelineLibrary(_ source: Pass.Library?, bundle: Bundle?) throws(RenderingError) -> PipelineLibrary {
        switch source {
        case .rendering: try pipelineLibrary()
        case .bundle(let owner): try pipelineLibrary(bundle: owner)
        case .pipeline(let library) where library.device === device: library
        case .pipeline: throw .init(.unmet(.sameDevice))
        case nil: try pipelineLibrary(bundle: bundle)
        }
    }

    public func flushPipelineArchive() async throws(RenderingError) {
        switch pipelineArchive {
        case let url?: try await pipelineLibrary().serializeArchive(to: url)
        case nil: ()
        }
    }

    public func run(_ passes: [Pass], bundle: Bundle? = nil, measurePasses: Bool = false) async throws(RenderingError) -> GPUCommitMetrics {
        let ticket = try await submit(passes, bundle: bundle, measurePasses: measurePasses)
        return try await ticket.completion()
    }

    public func run(bundle: Bundle? = nil, measurePasses: Bool = false, @PassBuilder _ passes: () throws(RenderingError) -> [Pass]) async throws(RenderingError) -> GPUCommitMetrics {
        let program = try passes()
        return try await run(program, bundle: bundle, measurePasses: measurePasses)
    }

    public func frame(for target: any MTLTexture, at time: Double, on ring: FrameRing? = nil) -> Frame { Frame(target: target, time: time, history: (ring ?? offscreen).history) }

    public func render(
        into target: any MTLTexture, at time: Double, bundle: Bundle? = nil, @PassBuilder _ passes: (Frame) throws(RenderingError) -> [Pass]
    ) async throws(RenderingError) -> GPUCommitMetrics {
        let program = try passes(frame(for: target, at: time))
        return try await run(program, bundle: bundle)
    }

    public func buildAccelerationStructure(
        _ descriptor: sending MTL4AccelerationStructureDescriptor, reading resources: [any MTLResource], after producers: [GPUSubmission] = [], waitingFor: [QueueEventWait] = []
    ) async throws(RenderingError) -> any MTLAccelerationStructure {
        let label = "Acceleration structure build"
        let sizes: MTLAccelerationStructureSizes
        switch (device.supportsRaytracing, resources.allSatisfy { $0.device === device }) {
        case (false, _): throw .init(.unmet(.rayTracing))
        case (true, false): throw .init(.unmet(.sameDevice))
        case (true, true): sizes = device.accelerationStructureSizes(descriptor: descriptor)
        }
        let structure: any MTLAccelerationStructure =
            switch sizes.accelerationStructureSize {
            case ...0: throw .init(.unmet(.parameters))
            default:
                switch device.makeAccelerationStructure(size: sizes.accelerationStructureSize) {
                case let structure?: structure
                case nil: throw .init(.unavailable(.accelerationStructure))
                }
            }
        let scratch: any MTLBuffer =
            switch device.makeBuffer(length: max(sizes.buildScratchBufferSize, 1), options: .storageModePrivate) {
            case let scratch?: scratch
            case nil: throw .init(.unavailable(.buffer(bytes: max(sizes.buildScratchBufferSize, 1))))
            }
        let uses =
            resources.map { PassResourceUsage(resource: $0, access: .read(stages: .accelerationStructure)) } + [
                PassResourceUsage(resource: structure, access: .write(stages: .accelerationStructure)), PassResourceUsage(resource: scratch, access: .write(stages: .accelerationStructure))
            ]
        let ticket = try await offscreen.submit(label: label, after: producers, waitingFor: waitingFor) { graph throws(RenderingError) in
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
    ) async throws(RenderingError) -> GPUSubmission {
        try await submit(
            passes, on: ring, bundle: bundle, drawable: drawable, presentation: presentation, label: label, after: producers, waitingFor: waitingFor, signaling: signaling,
            measurePasses: measurePasses, validate: {})
    }

    package func submit(
        _ passes: [Pass], on ring: FrameRing? = nil, bundle: Bundle? = nil, drawable: (any CAMetalDrawable)? = nil, presentation: DrawablePresentation = .immediate, label: String? = nil,
        after producers: [GPUSubmission] = [], waitingFor: [QueueEventWait] = [], signaling: [QueueEventSignal] = [], measurePasses: Bool = false, validate: @Sendable () throws(RenderingError) -> Void
    ) async throws(RenderingError) -> GPUSubmission {
        let ring = ring ?? offscreen
        try RenderingError.require(ring.device === device, .sameDevice)
        try await GPUSubmission.awaitSuccess(of: producers)
        try validate()
        let ordered: [PreparedPass]
        switch passes.count {
        case 0: ordered = []
        case 1: ordered = [try await prepare(passes[0].operation, ring: ring, bundle: bundle)]
        default:
            let prepared = await passes.concurrentMap { [self] pass in await Result { () async throws(RenderingError) in try await prepare(pass.operation, ring: ring, bundle: bundle) } }
            ordered = try prepared.map { outcome throws(RenderingError) in try outcome.get() }
        }
        let measurements = measurePasses && !ordered.isEmpty ? try PassMeasurements(labels: ordered.map(\.label), device: device) : nil
        return try await ring.submit(drawable: drawable, presentation: presentation, label: label, waitingFor: waitingFor, signaling: signaling, validate: validate) { graph throws(RenderingError) in
            switch measurements {
            case let measurements?:
                graph.measurements = measurements
                try traverse(Array(ordered.enumerated())[...]) { index, pass throws(RenderingError) in
                    graph.writeTimestamp(counterHeap: measurements.heap, index: index * 2)
                    try pass.encode(into: &graph)
                    graph.writeTimestamp(counterHeap: measurements.heap, index: index * 2 + 1)
                }
            case nil: try Self.encodePrepared(ordered, into: &graph, label: label)
            }
        }
    }

    fileprivate static func encode(_ passes: [Pass], into graph: inout PassGraph, using library: PipelineLibrary?, bundle: Bundle?, preparedOnly: Bool, label: String?) throws(RenderingError) {
        let device = graph.commandQueue.device
        let history = graph.history
        let ordered = try passes.map { pass throws(RenderingError) in try prepareSync(pass.operation, device: device, history: history, library: library, bundle: bundle, preparedOnly: preparedOnly) }
        try encodePrepared(ordered, into: &graph, label: label)
    }

    private static func encodePrepared(_ ordered: [PreparedPass], into graph: inout PassGraph, label: String? = nil) throws(RenderingError) {
        try traverse(ordered.chunked(on: \.encoding)[...]) { encoding, passes throws(RenderingError) in
            switch encoding {
            case .compute: try encodeCompute(passes, into: &graph, label: label)
            case .standalone: try traverse(passes) { pass throws(RenderingError) in try pass.encode(into: &graph) }
            }
        }
    }

    private static func encodeCompute(_ passes: ArraySlice<PreparedPass>, into graph: inout PassGraph, label: String?) throws(RenderingError) {
        let tables: [(any MTL4ArgumentTable)?] = try passes.map { pass throws(RenderingError) in
            switch pass {
            case .dispatch(let dispatch): try dispatch.arguments.makeTable(in: &graph)
            case .copy, .copyBuffer, .fill, .render, .spatial, .temporal, .model, .vector, .vectorRaster, .native: nil
            }
        }
        try graph.computePass(label: label ?? passes.first?.label) { scope in
            zip(passes, tables).forEach { pass, table in
                switch pass {
                case .dispatch(let dispatch): scope.encode(accessing: dispatch.usages) { encoder in dispatch.encode(table: table, into: &encoder) }
                case .copy(let source, let target): scope.copy(from: source, to: target)
                case .copyBuffer(let source, let sourceOffset, let target, let targetOffset, let size):
                    scope.copy(from: source, sourceOffset: sourceOffset, to: target, destinationOffset: targetOffset, size: size)
                case .fill(let buffer, let range, let value): scope.fill(buffer: buffer, range: range, value: value)
                case .render, .spatial, .temporal, .model, .vector, .vectorRaster, .native: ()
                }
            }
        }
    }

    private static func resolveLibrary(_ source: Pass.Library?, device: any MTLDevice, library: PipelineLibrary?, bundle: Bundle?) throws(RenderingError) -> PipelineLibrary {
        switch source {
        case .rendering: try shared(for: device).pipelineLibrary()
        case .bundle(let owner): try shared(for: device).pipelineLibrary(bundle: owner)
        case .pipeline(let explicit) where explicit.device === device: explicit
        case .pipeline: throw .init(.unmet(.sameDevice))
        case nil:
            switch library {
            case let explicit? where explicit.device === device: explicit
            case .some: throw .init(.unmet(.sameDevice))
            case nil: try shared(for: device).pipelineLibrary(bundle: bundle)
            }
        }
    }

    private static func prepareSync(
        _ operation: Pass.Operation, device: any MTLDevice, history: FrameHistory, library: PipelineLibrary?, bundle: Bundle?, preparedOnly: Bool
    ) throws(RenderingError) -> PreparedPass {
        switch operation {
        case .compute(let shader, let arguments, let grid):
            let (pipeline, name): (any MTLComputePipelineState, String) =
                switch shader {
                case .function(let name, let constants, let source):
                    (
                        try resolveLibrary(source, device: device, library: library, bundle: bundle).directComputePipeline(
                            functionName: name, constants: constants, reflection: Self.reflection, prepared: preparedOnly), name
                    )
                case .compiled(let pipeline): (pipeline, pipeline.label ?? "Compiled compute")
                }
            return try finalizeCompute(pipeline, name: name, arguments: arguments, grid: grid, device: device)
        case .render(let render, let commands):
            let attachments = try render.descriptor.withLock { descriptor throws(RenderingError) in try RenderAttachments(descriptor, device: device) }
            let prepared = try commands.map { command throws(RenderingError) in
                try prepareRenderSync(command, attachments: attachments, device: device, library: library, bundle: bundle, preparedOnly: preparedOnly)
            }
            return .render(render, attachments, prepared)
        case .copy(let source, let target): return try prepareCopy(source: source, target: target, device: device)
        case .copyBuffer(let source, let sourceOffset, let target, let targetOffset, let size):
            return try prepareCopyBuffer(source: source, sourceOffset: sourceOffset, target: target, targetOffset: targetOffset, size: size, device: device)
        case .fill(let buffer, let range, let value): return try prepareFill(buffer: buffer, range: range, value: value, device: device)
        case .spatial(let source, let target, let mode):
            return .spatial(source: source, target: target, scaler: try history.metalFX.spatial(source: source, target: target, mode: mode, device: device))
        case .temporal(let frame, let upscaler): return .temporal(frame, upscaler)
        case .native(let label, let usages, let body): return .native(label: label, usages: usages, body: body)
        case .model, .vector: throw .init(.unmet(.parameters))
        }
    }

    private static func prepareCopy(source: any MTLTexture, target: any MTLTexture, device: any MTLDevice) throws(RenderingError) -> PreparedPass {
        switch source {
        case let source where source.device === device && source.canCopy(to: target): .copy(source: source, target: target)
        default: throw .init(.unmet(source.device === device ? .parameters : .sameDevice))
        }
    }

    private static func prepareCopyBuffer(source: any MTLBuffer, sourceOffset: Int, target: any MTLBuffer, targetOffset: Int, size: Int, device: any MTLDevice) throws(RenderingError) -> PreparedPass {
        try RenderingError.require(source.device === device && target.device === device, .sameDevice)
        try RenderingError.require(
            size >= 0 && (0...source.length).contains(sourceOffset) && size <= source.length - sourceOffset && (0...target.length).contains(targetOffset) && size <= target.length - targetOffset,
            .region)
        return .copyBuffer(source: source, sourceOffset: sourceOffset, target: target, targetOffset: targetOffset, size: size)
    }

    private static func prepareFill(buffer: any MTLBuffer, range: Range<Int>, value: UInt8, device: any MTLDevice) throws(RenderingError) -> PreparedPass {
        try RenderingError.require(buffer.device === device, .sameDevice)
        try RenderingError.require((0...buffer.length).contains(range.lowerBound) && (0...buffer.length).contains(range.upperBound), .region)
        return .fill(buffer: buffer, range: range, value: value)
    }

    private static func finalizeCompute(
        _ pipeline: any MTLComputePipelineState, name: String, arguments: Pass.ComputeArguments, grid: Pass.Grid?, device: any MTLDevice
    ) throws(RenderingError) -> PreparedPass {
        let reflection = try reflected(pipeline.reflection?.bindings)
        let named =
            switch arguments {
            case .named(let arguments): arguments
            case .indexed(let bindings): try ReflectedArguments.named(bindings, reflected: reflection)
            }
        return try prepareDispatch(pipeline, reflection: reflection, name: name, arguments: named, grid: grid, device: device)
    }

    private func prepare(_ operation: Pass.Operation, ring: FrameRing, bundle: Bundle?) async throws(RenderingError) -> PreparedPass {
        try RenderingError.checkCancellation()
        switch operation {
        case .compute(let shader, let arguments, let grid):
            let (pipeline, name): (any MTLComputePipelineState, String) =
                switch shader {
                case .function(let name, let constants, let source):
                    (try await pipelineLibrary(source, bundle: bundle).computePipeline(functionName: name, constantValues: constants, reflection: Self.reflection), name)
                case .compiled(let pipeline): (pipeline, pipeline.label ?? "Compiled compute")
                }
            return try Self.finalizeCompute(pipeline, name: name, arguments: arguments, grid: grid, device: device)
        case .render(let render, let commands):
            let attachments = try render.descriptor.withLock { descriptor throws(RenderingError) in try RenderAttachments(descriptor, device: device) }
            let prepared: [PreparedRenderCommand] =
                switch commands.count {
                case 0: []
                case 1: [try await prepareRender(commands[0], attachments: attachments, bundle: bundle)]
                default: try await commands.concurrentMap { [self] command async throws(RenderingError) in try await prepareRender(command, attachments: attachments, bundle: bundle) }
                }
            return .render(render, attachments, prepared)
        case .copy(let source, let target): return try Self.prepareCopy(source: source, target: target, device: device)
        case .copyBuffer(let source, let sourceOffset, let target, let targetOffset, let size):
            return try Self.prepareCopyBuffer(source: source, sourceOffset: sourceOffset, target: target, targetOffset: targetOffset, size: size, device: device)
        case .fill(let buffer, let range, let value): return try Self.prepareFill(buffer: buffer, range: range, value: value, device: device)
        case .spatial(let source, let target, let mode):
            let scaler = try ring.history.metalFX.spatial(source: source, target: target, mode: mode, device: device)
            return .spatial(source: source, target: target, scaler: scaler)
        case .temporal(let frame, let upscaler): return .temporal(frame, upscaler)
        case .model(let name, let arguments, let dimensions, let source):
            let library = try pipelineLibrary(source, bundle: bundle)
            let baseline = try await library.machineLearningPipeline(functionName: name, inputDimensions: dimensions)
            let bindings = try Self.reflected(baseline.reflection?.bindings)
            try ReflectedArguments.validateNames(arguments, reflected: bindings)
            let inputShapes = bindings.compactMap { binding -> (index: Int, actual: [Int], reflected: [Int]?)? in
                switch (binding as? any MTLTensorBinding, binding.access, arguments[binding.name]) {
                case (let tensor?, .readOnly, .tensor(let input)): (binding.index, input.dimensions.extents, tensor.dimensions?.extents)
                default: nil
                }
            }
            let actual = Dictionary(uniqueKeysWithValues: inputShapes.map { ($0.index, $0.actual) })
            switch dimensions.first(where: { actual[$0.key] != $0.value }) {
            case nil: ()
            case .some: throw .init(.unmet(.parameters))
            }
            let specialized = Dictionary(uniqueKeysWithValues: inputShapes.filter { $0.reflected != $0.actual }.map { ($0.index, $0.actual) })
            let effective = specialized.merging(dimensions) { _, stated in stated }
            let pipeline = effective == dimensions ? baseline : try await library.machineLearningPipeline(functionName: name, inputDimensions: effective)
            let reflection = try Self.reflected(pipeline.reflection?.bindings)
            let bound = try ReflectedArguments(reflection, arguments: arguments, stages: .machineLearning, device: device)
            return .model(name: name, pipeline: pipeline, arguments: bound)
        case .vector(let scene, let target):
            try RenderingError.require(target.device === device, .sameDevice)
            try RenderingError.require(target.textureType == .type2D, .textureType(.type2D))
            try RenderingError.require(target.width == scene.viewportWidth && target.height == scene.viewportHeight, .matchingExtent)
            let library = try pipelineLibrary()
            switch target.usage {
            case let usage where usage.contains(.shaderWrite):
                let buffers = try await vectorPreparation.binned(for: scene, ring: ring, library: library)
                let pipeline = try await library.computePipeline(functionName: "vector_resolve_compute")
                return .vector(pipeline: pipeline, buffers: buffers, target: target)
            case let usage where usage.contains(.renderTarget): return .vectorRaster(try await prepareVectorRaster(scene: scene, target: target, library: library))
            default: throw .init(.unmet(.textureUsage(.shaderWrite)))
            }
        case .native(let label, let usages, let body): return .native(label: label, usages: usages, body: body)
        }
    }

    private func prepareRender(_ command: Pass.RenderCommand, attachments: RenderAttachments, bundle: Bundle?) async throws(RenderingError) -> PreparedRenderCommand {
        switch command.invocation {
        case .draw(let shader, let geometry):
            try Self.validateDraw(geometry)
            let pipeline: any MTLRenderPipelineState =
                switch shader {
                case .compiled(let state): state
                case .functions(let vertex, let fragment, let source, let constants, let vertexConstants, let blendModes, let writeMasks):
                    try await pipelineLibrary(source, bundle: bundle).renderPipeline(
                        vertexFunction: vertex, fragmentFunction: fragment, colorPixelFormats: attachments.colorFormats, blendModes: blendModes, rasterSampleCount: attachments.sampleCount,
                        writeMasks: writeMasks, functionConstants: constants, vertexConstants: vertexConstants, reflection: Self.reflection)
                }
            return try Self.finalizeRenderCommand(command, pipeline: pipeline, invocation: .draw(geometry), stages: [.vertex, .fragment], attachments: attachments, device: device)
        case .mesh(let state, let grid, let meshThreads, let configuredObjectThreads):
            let resolved = try Self.prepareMesh(state, grid: grid, meshThreads: meshThreads, objectThreads: configuredObjectThreads, device: device)
            return try Self.finalizeRenderCommand(command, pipeline: resolved.pipeline, invocation: resolved.invocation, stages: resolved.stages, attachments: attachments, device: device)
        }
    }

    private static func prepareRenderSync(
        _ command: Pass.RenderCommand, attachments: RenderAttachments, device: any MTLDevice, library: PipelineLibrary?, bundle: Bundle?, preparedOnly: Bool
    ) throws(RenderingError) -> PreparedRenderCommand {
        switch command.invocation {
        case .draw(let shader, let geometry):
            try validateDraw(geometry)
            let pipeline: any MTLRenderPipelineState =
                switch shader {
                case .compiled(let state): state
                case .functions(let vertex, let fragment, let source, let constants, let vertexConstants, let blendModes, let writeMasks):
                    try resolveLibrary(source, device: device, library: library, bundle: bundle).directRenderPipeline(
                        vertex: vertex, fragment: fragment, colorPixelFormats: attachments.colorFormats, blendModes: blendModes, rasterSampleCount: attachments.sampleCount, writeMasks: writeMasks,
                        functionConstants: constants, vertexConstants: vertexConstants, reflection: Self.reflection, prepared: preparedOnly)
                }
            return try finalizeRenderCommand(command, pipeline: pipeline, invocation: .draw(geometry), stages: [.vertex, .fragment], attachments: attachments, device: device)
        case .mesh(let state, let grid, let meshThreads, let configuredObjectThreads):
            let resolved = try prepareMesh(state, grid: grid, meshThreads: meshThreads, objectThreads: configuredObjectThreads, device: device)
            return try finalizeRenderCommand(command, pipeline: resolved.pipeline, invocation: resolved.invocation, stages: resolved.stages, attachments: attachments, device: device)
        }
    }

    private static func validateDraw(_ geometry: Pass.Draw) throws(RenderingError) {
        switch geometry {
        case .primitives(_, let count, let start, let instances, let baseInstance):
            try RenderingError.require(start >= 0 && count >= 0 && count <= Int.max - start && baseInstance >= 0 && instances >= 0 && instances <= Int.max - baseInstance, .parameters)
        case .indexed(_, _, _, _, let instances, _, let baseInstance): try RenderingError.require(baseInstance >= 0 && instances >= 0 && instances <= Int.max - baseInstance, .parameters)
        case .indirect, .indexedIndirect: ()
        }
    }

    private static func prepareMesh(
        _ state: any MTLRenderPipelineState, grid: Pass.MeshGrid, meshThreads: MTLSize, objectThreads configuredObjectThreads: MTLSize?, device: any MTLDevice
    ) throws(RenderingError) -> (pipeline: any MTLRenderPipelineState, invocation: PreparedRenderCommand.Invocation, stages: [Pass.RenderCommand.Stage]) {
        let limit = device.maxThreadsPerThreadgroup
        let requiredObject = state.requiredThreadsPerObjectThreadgroup
        let requiredMesh = state.requiredThreadsPerMeshThreadgroup
        let objectThreads = configuredObjectThreads ?? (positive(requiredObject) ? requiredObject : MTLSize(width: 1, height: 1, depth: 1))
        let objectMatches = !positive(requiredObject) || (objectThreads.width, objectThreads.height, objectThreads.depth) == (requiredObject.width, requiredObject.height, requiredObject.depth)
        let meshMatches = !positive(requiredMesh) || (meshThreads.width, meshThreads.height, meshThreads.depth) == (requiredMesh.width, requiredMesh.height, requiredMesh.depth)
        let validGrid: Bool =
            switch grid {
            case .threads(let threads), .threadgroups(let threads): positive(threads)
            case .indirect: true
            }
        try RenderingError.require(
            validGrid && objectMatches && meshMatches && validGroup(objectThreads, total: max(state.maxTotalThreadsPerObjectThreadgroup, 1), limit: limit)
                && validGroup(meshThreads, total: state.maxTotalThreadsPerMeshThreadgroup, limit: limit), .parameters)
        return (state, .mesh(grid, meshThreads: meshThreads, objectThreads: objectThreads), [.object, .mesh, .fragment])
    }

    private static func finalizeRenderCommand(
        _ command: Pass.RenderCommand, pipeline: any MTLRenderPipelineState, invocation: PreparedRenderCommand.Invocation, stages: [Pass.RenderCommand.Stage], attachments: RenderAttachments,
        device: any MTLDevice
    ) throws(RenderingError) -> PreparedRenderCommand {
        try RenderingError.require(pipeline.device === device, .sameDevice)
        try RenderingError.require(command.depthStencil.map { $0.device === device } ?? true, .sameDevice)
        let reflection = try reflection(of: pipeline)
        let reflected = stages.map { (stage: $0, bindings: $0.bindings(in: reflection)) }
        try ReflectedArguments.validateNames(command.sharedArguments, reflected: reflected.flatMap(\.bindings))
        let arguments = try reflected.map { stage, bindings throws(RenderingError) in
            let overrides: [String: Pass.Argument]? = try command.stageArguments[stage].map { stageArgs throws(RenderingError) in
                switch stageArgs {
                case .named(let named): named
                case .indexed(let indexed): try ReflectedArguments.named(indexed, reflected: bindings)
                }
            }
            let bound = try ReflectedArguments(bindings, arguments: command.sharedArguments, stages: stage.stages.hazards, device: device, overriding: overrides)
            return (stage: stage, bindings: bound)
        }
        let usages = arguments.flatMap(\.bindings.usages)
        try PassResourceUsage.validateTextureBindings(usages)
        try RenderingError.require(!StorageIdentity.overlaps(attachments.usages.flatMap(\.storageRegions), usages.flatMap(\.storageRegions)), .disjointStorage)
        let memoryLimit = device.maxThreadgroupMemoryLength
        let objectMemory = arguments.first { $0.stage == .object }?.bindings.threadgroupMemory ?? []
        let allocated = objectMemory.reduce(0) { total, binding in binding.length <= memoryLimit - total ? total + binding.length : memoryLimit + 1 }
        try RenderingError.require(allocated <= memoryLimit, .capacity(allocated, limit: memoryLimit))
        return PreparedRenderCommand(pipeline: pipeline, depthStencil: command.depthStencil, invocation: invocation, arguments: arguments)
    }

    private func prepareVectorRaster(scene: VectorSceneData, target: any MTLTexture, library: PipelineLibrary) async throws(RenderingError) -> VectorRasterPass {
        let label = "Vector raster"
        let winding = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: target.width, height: target.height, mipmapped: false)
        winding.storageMode = .memoryless
        winding.usage = .renderTarget
        let windingTexture: any MTLTexture =
            switch device.makeTexture(descriptor: winding) {
            case let texture?: texture
            case nil: throw .init(.unavailable(.texture(width: target.width, height: target.height)))
            }
        let background = scene.backgroundColor
        let descriptor = Pass.Render.color(
            target, load: .clear, clear: MTLClearColorMake(Double(background.x * background.w), Double(background.y * background.w), Double(background.z * background.w), Double(background.w)))
        descriptor.colorAttachments[1]?.texture = windingTexture
        descriptor.colorAttachments[1]?.loadAction = .clear
        descriptor.colorAttachments[1]?.storeAction = .dontCare
        let attachments = try RenderAttachments(descriptor, device: device)
        let render = Pass.Render(descriptor: descriptor, label: label)
        async let windingPipeline = Result { () async throws(RenderingError) in
            try await library.renderPipeline(
                vertexFunction: "vector_quad_vertex", fragmentFunction: "vector_winding_fragment", colorPixelFormats: attachments.colorFormats, rasterSampleCount: attachments.sampleCount,
                writeMasks: [[], .all])
        }
        async let resolve = Result { () async throws(RenderingError) in
            try await library.renderPipeline(
                vertexFunction: "vector_quad_vertex", fragmentFunction: "vector_resolve_fragment", colorPixelFormats: attachments.colorFormats, rasterSampleCount: attachments.sampleCount)
        }
        async let geometry = Result { () async throws(RenderingError) in try await vectorPreparation.raster(for: scene) }
        return VectorRasterPass(
            render: render, attachments: attachments, windingPipeline: try await windingPipeline.get(), resolvePipeline: try await resolve.get(), geometry: try await geometry.get(),
            primitiveCount: scene.primitives.count)
    }

    private static func prepareDispatch(
        _ pipeline: any MTLComputePipelineState, reflection: [any MTLBinding], name: String, arguments: [String: Pass.Argument], grid statedGrid: Pass.Grid?, device: any MTLDevice
    ) throws(RenderingError) -> PreparedPass {
        try RenderingError.require(pipeline.device === device, .sameDevice)
        try ReflectedArguments.validateNames(arguments, reflected: reflection)
        let bound = try ReflectedArguments(reflection, arguments: arguments, stages: .dispatch, device: device)
        try PassResourceUsage.validateTextureBindings(bound.usages)
        let grid: Pass.Grid
        switch statedGrid {
        case let stated?: grid = stated
        case nil:
            let output = reflection.lazy.filter { $0.isUsed && $0.type == .texture && $0.access != .readOnly }.min { lhs, rhs in lhs.index < rhs.index }
            switch output.flatMap({ arguments[$0.name] }) {
            case .texture(let texture): grid = .threads(MTLSize(width: texture.width, height: texture.height, depth: texture.textureType == .type3D ? texture.depth : texture.arrayLength))
            default: throw .init(.unmet(.requiredInput))
            }
        }
        let (group, indirectUsage): (MTLSize, PassResourceUsage?) =
            switch grid {
            case .indirect(let buffer, let offset):
                try { () throws(RenderingError) in
                    try RenderingError.require(buffer.device === device, .sameDevice)
                    return (
                        MTLSize(width: 1, height: 1, depth: 1),
                        try PassResourceUsage(
                            buffer: buffer, offset: offset, length: MemoryLayout<MTLDispatchThreadsIndirectArguments>.size, access: .read(stages: .dispatch),
                            alignment: MemoryLayout<MTLDispatchThreadsIndirectArguments>.alignment)
                    )
                }()
            case .threads, .threadgroups: (try Self.threadgroupSize(for: grid, pipeline: pipeline), nil)
            }
        let memoryLimit = device.maxThreadgroupMemoryLength
        let dynamicMemory = bound.threadgroupMemory.reduce(pipeline.staticThreadgroupMemoryLength) { total, binding in binding.length <= memoryLimit - total ? total + binding.length : memoryLimit + 1
        }
        try RenderingError.require(dynamicMemory <= memoryLimit, .capacity(dynamicMemory, limit: memoryLimit))
        return .dispatch(Dispatch(name: name, pipeline: pipeline, arguments: bound, grid: grid, group: group, indirectUsage: indirectUsage))
    }

    private static func reflected(_ bindings: [any MTLBinding]?) throws(RenderingError) -> [any MTLBinding] {
        switch bindings {
        case let bindings?: bindings
        case nil: throw .init(.unmet(.bindingReflection))
        }
    }

    private static func reflection(of pipeline: any MTLRenderPipelineState) throws(RenderingError) -> MTLRenderPipelineReflection {
        switch pipeline.reflection {
        case let reflection?: reflection
        case nil: throw .init(.unmet(.bindingReflection))
        }
    }

    package static func threadgroupSize(for grid: Pass.Grid, pipeline: any MTLComputePipelineState) throws(RenderingError) -> MTLSize {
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
        case .indirect: (extent, group) = (MTLSize(width: 1, height: 1, depth: 1), MTLSize(width: 1, height: 1, depth: 1))
        }
        let matches = !requiresGroup || (group.width, group.height, group.depth) == (required.width, required.height, required.depth)
        return switch group {
        case let group where matches && positive(extent) && validGroup(group, total: maximum, limit: limit): group
        default: throw .init(.unmet(.parameters))
        }
    }

    private static func positive(_ size: MTLSize) -> Bool { size.width > 0 && size.height > 0 && size.depth > 0 }

    private static func validGroup(_ size: MTLSize, total: Int, limit: MTLSize) -> Bool {
        positive(size) && size.width <= limit.width && size.height <= limit.height && size.depth <= limit.depth && size.width <= total / size.height / size.depth
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PassGraph {
    public mutating func encode(_ pass: Pass, using library: PipelineLibrary? = nil, bundle: Bundle? = nil, preparedOnly: Bool = false, label: String? = nil) throws(RenderingError) {
        try encode([pass], using: library, bundle: bundle, preparedOnly: preparedOnly, label: label)
    }

    public mutating func encode(_ passes: [Pass], using library: PipelineLibrary? = nil, bundle: Bundle? = nil, preparedOnly: Bool = false, label: String? = nil) throws(RenderingError) {
        try Renderer.encode(passes, into: &self, using: library, bundle: bundle, preparedOnly: preparedOnly, label: label)
    }
}

func traverse<Element, Failure: Error>(_ slice: ArraySlice<Element>, _ body: (Element) throws(Failure) -> Void) throws(Failure) {
    switch slice.first {
    case nil: ()
    case let element?:
        try body(element)
        try traverse(slice.dropFirst(), body)
    }
}
