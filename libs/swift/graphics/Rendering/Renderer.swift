internal import Algorithms
internal import Concurrency
public import Foundation
@unsafe @preconcurrency public import Metal
@unsafe @preconcurrency internal import MetalFX
public import QuartzCore
internal import Synchronization
internal import VectorLayout

// --- [TYPES] ---------------------------------------------------------------------------

private struct Dispatch: Sendable {
    let name: String
    let pipeline: any MTLComputePipelineState
    let arguments: ReflectedArguments
    let grid: Pass.Grid
    let group: MTLSize
    let indirectUsage: PassResourceUsage?

    var usages: [PassResourceUsage] { arguments.usages + [indirectUsage].compactMap(\.self) }

    var threadCount: Double {
        switch grid {
        case .threads(let threads, _): threads.count
        case .threadgroups(let groups, _), .cooperative(let groups, _): groups.count * group.count
        case .indirect, .indirectThreadgroups: 1
        }
    }

    func encode(table: (any MTL4ArgumentTable)?, into scope: inout ComputePassScope) {
        scope.setComputePipelineState(pipeline)
        scope.setArgumentTable(table)
        arguments.threadgroupMemory.forEach { binding in scope.encoder.setThreadgroupMemoryLength(binding.length, index: binding.index) }
        switch grid {
        case .threads(let threads, _): scope.encoder.dispatchThreads(threadsPerGrid: threads, threadsPerThreadgroup: group)
        case .threadgroups(let groups, _), .cooperative(let groups, _): scope.encoder.dispatchThreadgroups(threadgroupsPerGrid: groups, threadsPerThreadgroup: group)
        case .indirect(let buffer, let offset): scope.encoder.dispatchThreads(indirectBuffer: buffer.gpuAddress + UInt64(offset))
        case .indirectThreadgroups(let buffer, let offset, _): scope.encoder.dispatchThreadgroups(indirectBuffer: buffer.gpuAddress + UInt64(offset), threadsPerThreadgroup: group)
        }
    }
}

private struct PreparedRenderCommand: Sendable {
    enum Invocation: Sendable {
        case draw(Pass.Draw)
        case mesh(Pass.MeshGrid, meshThreads: MTLSize, objectThreads: MTLSize)
        case tile(MTLSize?)
    }

    let pipeline: any MTLRenderPipelineState
    let state: RenderState
    let invocation: Invocation
    let arguments: [(stage: Pass.RenderCommand.Stage, bindings: ReflectedArguments)]

    func encode(tables: [(any MTL4ArgumentTable)?], extent: SIMD2<Int>, into scope: inout RenderPassScope) throws(RenderingError) {
        let usages = arguments.flatMap(\.bindings.usages)
        scope.setRenderPipelineState(pipeline)
        scope.configure(state, extent: extent)
        zip(arguments, tables).forEach { argument, table in scope.setArgumentTable(table, atStages: argument.stage.stages.table) }
        switch invocation {
        case .draw(.primitives(let primitive, let count, let start, let instances, let baseInstance)):
            try scope.prepareDraw(usages)
            scope.encoder.drawPrimitives(primitiveType: primitive, vertexStart: start, vertexCount: count, instanceCount: instances, baseInstance: baseInstance)
        case .draw(.indexed(let primitive, let type, let buffer, let indices, let instances, let baseVertex, let baseInstance)):
            try scope.drawIndexedPrimitives(
                primitiveType: primitive, indexType: type, indexBuffer: buffer, indices: indices, instanceCount: instances, baseVertex: baseVertex, baseInstance: baseInstance, usages: usages)
        case .draw(.indirect(let primitive, let buffer, let offset)): try scope.drawPrimitives(primitiveType: primitive, indirectBuffer: buffer, indirectOffset: offset, usages: usages)
        case .draw(.indexedIndirect(let primitive, let type, let buffer, let indices, let indirect, let offset)):
            try scope.drawIndexedPrimitives(primitiveType: primitive, indexType: type, indexBuffer: buffer, indices: indices, indirectBuffer: indirect, indirectOffset: offset, usages: usages)
        case .tile(let threads):
            let tile = MTLSize(width: scope.encoder.tileWidth, height: scope.encoder.tileHeight, depth: 1)
            let size = threads ?? tile
            try RenderingError.require(size.depth == 1 && (1...tile.width).contains(size.width) && (1...tile.height).contains(size.height), .region)
            arguments.flatMap(\.bindings.threadgroupMemory).forEach { scope.encoder.setThreadgroupMemoryLength($0.length, offset: 0, index: $0.index) }
            try scope.prepareDraw(usages)
            scope.encoder.dispatchThreadsPerTile(size)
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
    let pipeline: any MTLRenderPipelineState
    let buffers: VectorSceneBuffers

    func encode(into graph: inout PassGraph) throws(RenderingError) {
        let resources = buffers.resolveBuffers
        let table = try graph.argumentTable(buffers: resources.map { .buffer($0) })
        let images = buffers.scene.images
        images.forEach { graph.residency.retain($0) }
        let usages = resources.map { PassResourceUsage(resource: $0, access: .read(stages: [.vertex, .fragment])) } + images.map { PassResourceUsage(resource: $0, access: .read(stages: .fragment)) }
        try render.descriptor.withLock { descriptor throws(RenderingError) in
            try graph.renderPass(descriptor: descriptor, label: render.label, outputs: attachments.usages, usages: usages) { scope in
                scope.setArgumentTable(table, atStages: [.vertex, .fragment])
                scope.setRenderPipelineState(pipeline)
                scope.encoder.drawPrimitives(primitiveType: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: buffers.scene.shapes.count)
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
    case effect(label: String, encode: @Sendable (inout PassGraph) throws(RenderingError) -> Void)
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
        case .effect(let label, _): label
        case .model(let name, _, _): name
        case .vector: "Vector resolve"
        case .vectorRaster(let raster): raster.render.label
        case .native(let label, _, _): label
        }
    }

    var work: CommandCosts.Work {
        func area(_ texture: (any MTLTexture)?) -> Double { texture.map { MTLSize(width: $0.width, height: $0.height, depth: $0.depth * $0.arrayLength).count } ?? 1 }
        return switch self {
        case .dispatch(let dispatch): CommandCosts.Work(.pipeline(ObjectIdentifier(dispatch.pipeline)), dispatch.threadCount)
        case .render(_, let attachments, _): CommandCosts.Work(.pass(label), area(attachments.usages.first?.resource as? any MTLTexture))
        case .copy(_, let target): CommandCosts.Work(.transfer, Double(target.allocatedSize))
        case .copyBuffer(_, _, _, _, let size): CommandCosts.Work(.transfer, Double(size))
        case .fill(_, let range, _): CommandCosts.Work(.transfer, Double(range.count))
        case .spatial(_, let target, _), .vector(_, _, let target): CommandCosts.Work(.pass(label), area(target))
        case .vectorRaster(let raster): CommandCosts.Work(.pass(label), area(raster.attachments.usages.first?.resource as? any MTLTexture))
        case .effect, .model, .native: CommandCosts.Work(.pass(label))
        }
    }

    var acceptsComputeBatch: Bool {
        switch self {
        case .dispatch, .copy, .copyBuffer, .fill: true
        case .render, .spatial, .effect, .model, .vector, .vectorRaster, .native: false
        }
    }

    func makeComputeTable(in graph: inout PassGraph) throws(RenderingError) -> (any MTL4ArgumentTable)? {
        switch self {
        case .dispatch(let dispatch): try dispatch.arguments.makeTable(in: &graph)
        default: nil
        }
    }

    func encodeCompute(table: (any MTL4ArgumentTable)?, into scope: inout ComputePassScope) {
        switch self {
        case .dispatch(let dispatch): scope.encode(accessing: dispatch.usages) { encoder in dispatch.encode(table: table, into: &encoder) }
        case .copy(let source, let target): scope.copy(from: source, to: target)
        case .copyBuffer(let source, let sourceOffset, let target, let targetOffset, let size):
            scope.copy(from: source, sourceOffset: sourceOffset, to: target, destinationOffset: targetOffset, size: size)
        case .fill(let buffer, let range, let value): scope.fill(buffer: buffer, range: range, value: value)
        default: ()
        }
    }

    func encode(into graph: inout PassGraph) throws(RenderingError) {
        switch self {
        case .dispatch, .copy, .copyBuffer, .fill:
            let table = try makeComputeTable(in: &graph)
            try graph.computePass(label: label) { scope in encodeCompute(table: table, into: &scope) }
        case .render(let render, let attachments, let commands):
            let tables = try commands.map { command throws(RenderingError) in try command.arguments.map { argument throws(RenderingError) in try argument.bindings.makeTable(in: &graph) } }
            try render.descriptor.withLock { descriptor throws(RenderingError) in
                descriptor.imageblockSampleLength = commands.reduce(descriptor.imageblockSampleLength) { length, command in max(length, command.pipeline.imageblockSampleLength) }
                try graph.renderPass(descriptor: descriptor, label: render.label, outputs: attachments.usages) { scope throws(RenderingError) in
                    _ = try zip(commands, tables).map { command, tables throws(RenderingError) in try command.encode(tables: tables, extent: attachments.extent, into: &scope) }
                }
            }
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
        case .effect(_, let encode): try encode(&graph)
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
            let threads = MTLSize(width: target.width, height: target.height, depth: 1)
            let group = try Renderer.threadgroupSize(for: .threads(threads), pipeline: pipeline)
            let tables = try buffers.bindResolve(output: target, into: &graph)
            let usages = buffers.reads + [PassResourceUsage(resource: target, access: .write(stages: .dispatch)), PassResourceUsage(resource: buffers.colors, access: .readWrite(stages: .dispatch))]
            try graph.computePass(label: label, usages: usages) { scope in
                scope.setComputePipelineState(pipeline)
                tables.enumerated().forEach { index, table in
                    switch index {
                    case 0: ()
                    default: scope.encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    }
                    scope.setArgumentTable(table)
                    scope.encoder.dispatchThreads(threadsPerGrid: threads, threadsPerThreadgroup: group)
                }
            }
        case .vectorRaster(let raster): try raster.encode(into: &graph)
        case .native(let label, let usages, let body): try graph.computePass(label: label, usages: usages, body)
        }
    }
}

public final class Renderer: Sendable {
    package enum FrameAttempt: Sendable {
        case submitted(GPUSubmission)
        case skipped
        case mustWait
    }

    private static let renderers = Mutex<[ObjectIdentifier: Renderer]>([:])
    private static let defaultDevice = MTLCreateSystemDefaultDevice()

    public let device: any MTLDevice
    private let configuration: FrameRing.Configuration
    private let ring: Mutex<FrameRing>
    private let pacer = CommandPacer()
    let imageContexts = Mutex<[Bool: ImageResources]>([:])
    private let libraries = Mutex<[ShaderBundle: PipelineLibrary]>([:])
    private let pipelineArchive: URL?

    public convenience init(device: any MTLDevice, depth: RingDepth = .triple, pipelineArchive: URL? = nil) throws(RenderingError) {
        try self.init(device: device, configuration: FrameRing.Configuration(depth: depth, label: "Rendering.Offscreen"), pipelineArchive: pipelineArchive)
    }

    public init(device: any MTLDevice, configuration: FrameRing.Configuration, pipelineArchive: URL? = nil) throws(RenderingError) {
        device.shouldMaximizeConcurrentCompilation = true
        self.device = device
        self.pipelineArchive = pipelineArchive
        self.configuration = configuration
        ring = Mutex(try FrameRing(device: device, configuration: configuration))
    }

    package var offscreen: FrameRing {
        ring.withLock { held in
            held = held.needsReplacement ? (try? FrameRing(device: device, configuration: configuration)) ?? held : held
            return held
        }
    }

    public static var shared: Renderer {
        get throws(RenderingError) {
            switch defaultDevice {
            case let device?: try shared(for: device)
            case nil: throw .unavailable(.device)
            }
        }
    }

    public static func shared(for device: any MTLDevice) throws(RenderingError) -> Renderer {
        try renderers.withLock { renderers throws(RenderingError) in
            let key = ObjectIdentifier(device)
            switch renderers[key] {
            case let renderer?: return renderer
            case nil:
                let environment = ProcessInfo.processInfo.environment
                let archive: URL? =
                    switch (environment["MTL_SHADER_VALIDATION"] == "1", environment["METAL_PIPELINE_ARCHIVE_DIR"]) {
                    case (true, _): nil
                    case (false, let explicit?) where !explicit.isEmpty: URL(filePath: explicit, directoryHint: .isDirectory)
                    case (false, _): FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.appending(path: "metal-pipeline-archives", directoryHint: .isDirectory)
                    }
                let renderer = try Renderer(device: device, pipelineArchive: archive)
                renderers[key] = renderer
                return renderer
            }
        }
    }

    // --- [PIPELINES]

    public func pipelineLibrary(bundle: ShaderBundle? = nil) throws(RenderingError) -> PipelineLibrary {
        let key = bundle ?? .rendering
        return try libraries.withLock { libraries throws(RenderingError) in
            switch libraries[key] {
            case let library?: return library
            case nil:
                let archives = pipelineArchive.map { folder in PipelineArchives(of: key, in: folder, device: device) }
                let library = try PipelineLibrary(
                    device: device, bundle: key, capture: archives == nil ? [] : .captureBinaries, lookupArchives: archives?.load { url in try? device.pipelineArchive(at: url) } ?? [])
                libraries[key] = library
                return library
            }
        }
    }

    private func pipelineLibrary(for source: Pass.Library?, bundle: ShaderBundle?) throws(RenderingError) -> PipelineLibrary {
        try Self.pipelineLibrary(source, device: device, bundle: bundle, load: pipelineLibrary(bundle:))
    }

    private static func pipelineLibrary(
        _ source: Pass.Library?, device: any MTLDevice, bundle: ShaderBundle?, fallback: PipelineLibrary? = nil, load: (ShaderBundle?) throws(RenderingError) -> PipelineLibrary
    ) throws(RenderingError) -> PipelineLibrary {
        switch source ?? fallback.map(Pass.Library.pipeline) {
        case .rendering: try load(nil)
        case .bundle(let owner): try load(owner)
        case .pipeline(let library) where library.device === device: library
        case .pipeline: throw .unmet(.sameDevice)
        case nil: try load(bundle)
        }
    }

    public func flushPipelineArchive() async throws(RenderingError) {
        let compiled = libraries.withLock { libraries in libraries.filter { _, library in library.hasUnsavedPipelines } }
        let flushes = pipelineArchive.map { folder in compiled.map { bundle, library in (library, PipelineArchives(of: bundle, in: folder, device: device)) } } ?? []
        _ = try await flushes.concurrentMap(maxConcurrent: 1) { library, archives async throws(RenderingError) in try await library.serializeArchive(to: archives.next()) }
    }

    // --- [SUBMISSION]

    public func run(_ passes: [Pass], bundle: ShaderBundle? = nil, measurePasses: Bool = false) async throws(RenderingError) -> GPUCommitMetrics {
        let ticket = try await submit(passes, bundle: bundle, measurePasses: measurePasses)
        return try await ticket.completion()
    }

    public func run(bundle: ShaderBundle? = nil, measurePasses: Bool = false, @ListBuilder<Pass> _ passes: () throws(RenderingError) -> [Pass]) async throws(RenderingError) -> GPUCommitMetrics {
        let program = try passes()
        return try await run(program, bundle: bundle, measurePasses: measurePasses)
    }

    public func frame(for target: any MTLTexture, at time: Double, on ring: FrameRing? = nil) -> Frame { Frame(target: target, time: time, history: (ring ?? offscreen).history) }

    public func render(
        into target: any MTLTexture, at time: Double, bundle: ShaderBundle? = nil, @ListBuilder<Pass> _ passes: (Frame) throws(RenderingError) -> [Pass]
    ) async throws(RenderingError) -> GPUCommitMetrics {
        let program = try passes(frame(for: target, at: time))
        return try await run(program, bundle: bundle)
    }

    public func submit(
        _ passes: [Pass], on ring: FrameRing? = nil, bundle: ShaderBundle? = nil, drawable: (any CAMetalDrawable)? = nil, presentation: DrawablePresentation = .immediate, label: String? = nil,
        after producers: [GPUSubmission] = [], waitingFor: [QueueEventWait] = [], signaling: [QueueEventSignal] = [], measurePasses: Bool = false
    ) async throws(RenderingError) -> GPUSubmission {
        try await submit(
            passes, on: ring, bundle: bundle, drawable: drawable, presentation: presentation, label: label, after: producers, waitingFor: waitingFor, signaling: signaling,
            measurePasses: measurePasses, validate: {})
    }

    package func submit(
        _ passes: [Pass], on ring: FrameRing? = nil, bundle: ShaderBundle? = nil, drawable: (any CAMetalDrawable)? = nil, presentation: DrawablePresentation = .immediate, label: String? = nil,
        after producers: [GPUSubmission] = [], waitingFor: [QueueEventWait] = [], signaling: [QueueEventSignal] = [], measurePasses: Bool = false, validate: @Sendable () throws(RenderingError) -> Void
    ) async throws(RenderingError) -> GPUSubmission {
        let ring = ring ?? offscreen
        try RenderingError.require(ring.device === device, .sameDevice)
        try await GPUSubmission.awaitSuccess(of: producers)
        try validate()
        let passes = try placed(passes)
        let ordered = try await prepared(passes, on: ring, bundle: bundle)
        let works = ordered.map(\.work)
        try await ring.waitForEvents(waitingFor)
        return try await ring.inTurn { () async throws(RenderingError) in
            func send(
                _ command: Range<Int>, drawable: (any CAMetalDrawable)? = nil, presentation: DrawablePresentation = .immediate, signaling: [QueueEventSignal] = []
            ) async throws(RenderingError) -> GPUSubmission {
                let passes = Array(ordered[command])
                return try await PipelineWaits.retrying { compiling async throws(RenderingError) in
                    try await ring.waitingForMemory { () async throws(RenderingError) in
                        try await ring.submit(
                            drawable: drawable, presentation: presentation, label: label, signaling: signaling, validate: validate,
                            ended: { [pacer] seconds in pacer.record(works[command], in: seconds) }
                        ) { graph throws(RenderingError) in try compiling.collecting { () throws(RenderingError) in try Self.encode(passes, into: &graph, label: label, measured: measurePasses) } }
                    }
                }
            }
            var earlier: [GPUCommitMetrics] = []
            let last = try await pacer.sendUntilLast(of: works[...]) { command throws(RenderingError) in earlier.append(try await send(command).completion()) }
            return try await send(last, drawable: drawable, presentation: presentation, signaling: signaling).following(earlier)
        }
    }

    package func trySubmit(
        _ passes: [Pass], on ring: FrameRing, bundle: ShaderBundle? = nil, drawable: any CAMetalDrawable, label: String? = nil, validate: () throws(RenderingError) -> Void
    ) throws(RenderingError) -> FrameAttempt {
        try RenderingError.require(ring.device === device, .sameDevice)
        func load(_ source: Pass.Library?) throws(RenderingError) -> PipelineLibrary { try pipelineLibrary(for: source, bundle: bundle) }
        let attempts = try placed(passes).map { pass in Result { () throws(RenderingError) in try Self.prepare(pass.operation, device: device, history: ring.history, load: load) } }
        let ready = try attempts.map { attempt throws(RenderingError) in try attempt.get() }
        let ordered = ready.compactMap(\.self)
        return switch ordered.count == ready.count && pacer.sendsAtOnce(ordered.map(\.work)) {
        case true: try submit(ordered, on: ring, drawable: drawable, label: label, validate: validate)
        case false: .mustWait
        }
    }

    private func submit(_ passes: [PreparedPass], on ring: FrameRing, drawable: any CAMetalDrawable, label: String?, validate: () throws(RenderingError) -> Void) throws(RenderingError) -> FrameAttempt
    {
        let works = passes.map(\.work)
        let submission = try ring.trySubmit(
            drawable: { drawable }, presentation: .manual, label: label, ended: { [pacer] seconds in pacer.record(works, in: seconds) },
            encode: { graph throws(RenderingError) in
                try validate()
                try Self.encodePrepared(passes, into: &graph, label: label)
                try validate()
            })
        return submission.map(FrameAttempt.submitted) ?? .skipped
    }

    private func placed(_ passes: [Pass]) throws(RenderingError) -> [Pass] {
        try Pass.placing(passes) { transient throws(RenderingError) in try device.buffer(of: UInt8.self, count: transient.bytes, label: transient.label) }
    }

    private static func encode(_ passes: [PreparedPass], into graph: inout PassGraph, label: String?, measured: Bool) throws(RenderingError) {
        let measurements = measured && !passes.isEmpty ? graph.measurePasses(labels: passes.map(\.label)) : nil
        switch measurements {
        case let measurements?:
            graph.writeTimestamp(counterHeap: measurements.heap, index: 0)
            _ = try passes.enumerated().map { index, pass throws(RenderingError) in
                try pass.encode(into: &graph)
                graph.writeTimestamp(counterHeap: measurements.heap, index: index + 1)
            }
        case nil: try encodePrepared(passes, into: &graph, label: label)
        }
    }

    // --- [ENCODING]

    fileprivate static func encode(_ passes: [Pass], into graph: inout PassGraph, using library: PipelineLibrary?, bundle: ShaderBundle?, label: String?) throws(RenderingError) {
        let device = graph.commandQueue.device
        let history = graph.history
        let placed = try Pass.placing(passes) { transient throws(RenderingError) in try graph.buffer(for: transient) }
        func load(_ source: Pass.Library?) throws(RenderingError) -> PipelineLibrary {
            try pipelineLibrary(source, device: device, bundle: bundle, fallback: library) { owner throws(RenderingError) in try shared(for: device).pipelineLibrary(bundle: owner) }
        }
        let attempts = placed.map { pass in
            Result { () throws(RenderingError) -> PreparedPass in
                switch try prepare(pass.operation, device: device, history: history, load: load) {
                case let prepared?: prepared
                case nil: throw .unmet(.parameters)
                }
            }
        }
        let ordered = try attempts.map { attempt throws(RenderingError) in try attempt.get() }
        try encodePrepared(ordered, into: &graph, label: label)
    }

    private static func encodePrepared(_ ordered: [PreparedPass], into graph: inout PassGraph, label: String? = nil) throws(RenderingError) {
        _ = try ordered.lazy.chunked(on: \.acceptsComputeBatch).map { batch, passes throws(RenderingError) in
            switch batch {
            case true:
                let tables = try passes.map { pass throws(RenderingError) in try pass.makeComputeTable(in: &graph) }
                try graph.computePass(label: label ?? passes.first?.label) { scope in zip(passes, tables).forEach { pass, table in pass.encodeCompute(table: table, into: &scope) } }
            case false: _ = try passes.map { pass throws(RenderingError) in try pass.encode(into: &graph) }
            }
        }
    }

    // --- [PREPARATION]

    public func prepare(_ passes: [Pass], on ring: FrameRing? = nil, bundle: ShaderBundle? = nil) async throws(RenderingError) { _ = try await prepared(passes, on: ring ?? offscreen, bundle: bundle) }

    private func prepared(_ passes: [Pass], on ring: FrameRing, bundle: ShaderBundle?) async throws(RenderingError) -> [PreparedPass] {
        func load(_ source: Pass.Library?) throws(RenderingError) -> PipelineLibrary { try pipelineLibrary(for: source, bundle: bundle) }
        let ready = try await PipelineWaits.retrying { [device] compiling async throws(RenderingError) in
            try RenderingError.checkCancellation()
            let attempts = try compiling.collecting { () throws(RenderingError) in
                passes.map { pass in Result { () throws(RenderingError) in try Self.prepare(pass.operation, device: device, history: ring.history, load: load) } }
            }
            return try attempts.map { attempt throws(RenderingError) in try attempt.get() }
        }
        let immediate = ready.compactMap(\.self)
        return switch immediate.count {
        case passes.count: immediate
        default:
            try await Array(zip(passes, ready)).concurrentMap { [self] entry async throws(RenderingError) in
                let (pass, ready) = entry
                return switch ready {
                case let ready?: ready
                case nil: try await prepareAwaited(pass.operation, ring: ring, bundle: bundle)
                }
            }
        }
    }

    private static func prepare(
        _ operation: Pass.Operation, device: any MTLDevice, history: FrameHistory, load: (Pass.Library?) throws(RenderingError) -> PipelineLibrary
    ) throws(RenderingError) -> PreparedPass? {
        switch operation {
        case .compute(let shader, let arguments, let grid):
            let (pipeline, name): (any MTLComputePipelineState, String) =
                switch shader {
                case .function(let name, let constants, let source): (try load(source).prepared(ComputeRequest(name, constants: constants)), name)
                case .compiled(let pipeline): (pipeline, pipeline.label ?? "Compiled compute")
                }
            return try finalizeCompute(pipeline, name: name, arguments: arguments, grid: grid, device: device)
        case .render(let render, let commands):
            let attachments = try render.attachments(on: device)
            let attempts = commands.map { command in Result { () throws(RenderingError) in try prepareRender(command, attachments: attachments, device: device, load: load) } }
            return .render(render, attachments, try attempts.map { attempt throws(RenderingError) in try attempt.get() })
        case .copy(let source, let target): return try prepareCopy(source: source, target: target, device: device)
        case .copyBuffer(let source, let sourceOffset, let target, let targetOffset, let size):
            return try prepareCopyBuffer(source: source, sourceOffset: sourceOffset, target: target, targetOffset: targetOffset, size: size, device: device)
        case .fill(let buffer, let range, let value): return try prepareFill(buffer: buffer, range: range, value: value, device: device)
        case .spatial(let source, let target, let mode):
            return .spatial(source: source, target: target, scaler: try history.metalFX.spatial(source: source, target: target, mode: mode, device: device))
        case .effect(let label, let encode): return .effect(label: label, encode: encode)
        case .native(let label, let usages, let body): return .native(label: label, usages: usages, body: body)
        case .model, .vector, .fillTransient: return nil
        }
    }

    private static func prepareCopy(source: any MTLTexture, target: any MTLTexture, device: any MTLDevice) throws(RenderingError) -> PreparedPass {
        switch source {
        case let source where source.device === device && source.canCopy(to: target): .copy(source: source, target: target)
        default: throw .unmet(source.device === device ? .parameters : .sameDevice)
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

    private func prepareAwaited(_ operation: Pass.Operation, ring: FrameRing, bundle: ShaderBundle?) async throws(RenderingError) -> PreparedPass {
        switch operation {
        case .model(let name, let arguments, let dimensions, let source):
            let library = try pipelineLibrary(for: source, bundle: bundle)
            let bindings: [any MTLBinding] =
                switch library.library.reflection(functionName: name) {
                case let reflection?: reflection.bindings
                case nil: try Self.reflected(await library.machineLearningPipeline(functionName: name, inputDimensions: dimensions).reflection?.bindings)
                }
            let inputShapes = bindings.compactMap { binding -> (index: Int, actual: [Int], reflected: [Int]?)? in
                switch (binding as? any MTLTensorBinding, binding.access, arguments[binding]) {
                case (let tensor?, .readOnly, .tensor(let input)): (binding.index, input.dimensions.extents, tensor.dimensions?.extents)
                default: nil
                }
            }
            let actual = Dictionary(uniqueKeysWithValues: inputShapes.map { ($0.index, $0.actual) })
            switch dimensions.first(where: { actual[$0.key] != $0.value }) {
            case nil: ()
            case .some: throw .unmet(.parameters)
            }
            let specialized = Dictionary(uniqueKeysWithValues: inputShapes.filter { $0.reflected != $0.actual }.map { ($0.index, $0.actual) })
            let effective = specialized.merging(dimensions) { _, stated in stated }
            let pipeline = try await library.machineLearningPipeline(functionName: name, inputDimensions: effective)
            let reflection = try Self.reflected(pipeline.reflection?.bindings)
            let bound = try ReflectedArguments(reflection, arguments: arguments, stages: .machineLearning, device: device)
            return .model(name: name, pipeline: pipeline, arguments: bound)
        case .vector(let scene, let target):
            try RenderingError.require(target.device === device, .sameDevice)
            let library = try pipelineLibrary()
            switch target.usage {
            case _ where scene.prefersRaster(target): return .vectorRaster(try await prepareVectorRaster(scene: scene, target: target, ring: ring, library: library))
            case let usage where usage.contains(.shaderWrite):
                async let resolve = Result { () async throws(RenderingError) in try await library.pipeline(for: .vector(scene.resolveKind)) }
                let buffers = try await scene.makeBuffers(frameRing: ring, pipelineLibrary: library)
                return .vector(pipeline: try await resolve.get(), buffers: buffers, target: target)
            default: throw .unmet(.textureUsage(.shaderWrite))
            }
        default: throw .unmet(.parameters)
        }
    }

    private static func reflected(_ bindings: [any MTLBinding]?) throws(RenderingError) -> [any MTLBinding] {
        switch bindings {
        case let bindings?: bindings
        case nil: throw .unmet(.bindingReflection)
        }
    }

    // --- [RENDER]

    private static func prepareRender(
        _ command: Pass.RenderCommand, attachments: RenderAttachments, device: any MTLDevice, load: (Pass.Library?) throws(RenderingError) -> PipelineLibrary
    ) throws(RenderingError) -> PreparedRenderCommand {
        try attachments.validate(command.state)
        func request(
            _ stages: RenderRequest.Stages, _ fragment: String?, _ constants: FunctionConstants, _ geometry: FunctionConstants?, _ blends: [PipelineBlendMode], _ masks: [MTLColorWriteMask]
        ) -> RenderRequest {
            let formats = attachments.colorFormats.enumerated().map { index, format in
                RenderRequest.Attachment(format, blend: index < blends.count ? blends[index] : .disabled, writeMask: index < masks.count ? masks[index] : .all)
            }
            return RenderRequest(stages, fragment: fragment, attachments: formats, constants: constants, geometryConstants: geometry, sampleCount: attachments.sampleCount)
        }
        func pipeline(_ shader: Pass.RenderShader) throws(RenderingError) -> any MTLRenderPipelineState {
            switch shader {
            case .compiled(let state): state
            case .functions(let vertex, let fragment, let source, let constants, let geometry, let blends, let masks):
                try load(source).prepared(request(.vertex(vertex), fragment, constants, geometry, blends, masks))
            case .mesh(let mesh, let object, let fragment, let source, let constants, let blends, let masks):
                try load(source).prepared(request(.mesh(mesh, object: object), fragment, constants, nil, blends, masks))
            }
        }
        switch command.invocation {
        case .draw(let shader, let geometry):
            try validateDraw(geometry)
            return try finalizeRenderCommand(command, pipeline: pipeline(shader), invocation: .draw(geometry), stages: [.vertex, .fragment], attachments: attachments, device: device)
        case .mesh(let shader, let grid, let meshThreads, let configuredObjectThreads):
            let state = try pipeline(shader)
            let invocation = try prepareMesh(state, grid: grid, meshThreads: meshThreads, objectThreads: configuredObjectThreads, device: device)
            return try finalizeRenderCommand(command, pipeline: state, invocation: invocation, stages: [.object, .mesh, .fragment], attachments: attachments, device: device)
        case .tile(let function, let source, let constants, let threads):
            let state = try load(source).prepared(request(.tile(function), nil, constants, nil, [], []))
            return try finalizeRenderCommand(command, pipeline: state, invocation: .tile(threads), stages: [.tile], attachments: attachments, device: device)
        }
    }

    private static let maximumCount = Int(UInt32.max)

    private static func validateDraw(_ geometry: Pass.Draw) throws(RenderingError) {
        switch geometry {
        case .primitives(_, let count, let start, let instances, let baseInstance):
            try RenderingError.require(start >= 0 && count >= 0 && count <= maximumCount - start && baseInstance >= 0 && instances >= 0 && instances <= maximumCount - baseInstance, .parameters)
        case .indexed(_, _, _, _, let instances, _, let baseInstance): try RenderingError.require(baseInstance >= 0 && instances >= 0 && instances <= maximumCount - baseInstance, .parameters)
        case .indirect, .indexedIndirect: ()
        }
    }

    private static func prepareMesh(
        _ state: any MTLRenderPipelineState, grid: Pass.MeshGrid, meshThreads: MTLSize, objectThreads configuredObjectThreads: MTLSize?, device: any MTLDevice
    ) throws(RenderingError) -> PreparedRenderCommand.Invocation {
        let limit = device.maxThreadsPerThreadgroup
        let requiredObject = state.requiredThreadsPerObjectThreadgroup
        let requiredMesh = state.requiredThreadsPerMeshThreadgroup
        let objectThreads = configuredObjectThreads ?? (positive(requiredObject) ? requiredObject : MTLSize(width: 1, height: 1, depth: 1))
        let objectMatches = !positive(requiredObject) || (objectThreads.width, objectThreads.height, objectThreads.depth) == (requiredObject.width, requiredObject.height, requiredObject.depth)
        let meshMatches = !positive(requiredMesh) || (meshThreads.width, meshThreads.height, meshThreads.depth) == (requiredMesh.width, requiredMesh.height, requiredMesh.depth)
        let validGrid: Bool =
            switch grid {
            case .threads(let threads): isCountable(threads)
            case .threadgroups(let groups): isCountable(groups, by: objectThreads) && (state.maxTotalThreadsPerObjectThreadgroup > 0 || groups.count <= Double(state.maxTotalThreadgroupsPerMeshGrid))
            case .indirect:
                try { () throws(RenderingError) in
                    try RenderingError.require(device.supportsFamily(.apple9), .deviceFamily(.apple9))
                    return true
                }()
            }
        try RenderingError.require(
            validGrid && objectMatches && meshMatches && validGroup(objectThreads, total: max(state.maxTotalThreadsPerObjectThreadgroup, 1), limit: limit)
                && validGroup(meshThreads, total: state.maxTotalThreadsPerMeshThreadgroup, limit: limit), .parameters)
        return .mesh(grid, meshThreads: meshThreads, objectThreads: objectThreads)
    }

    private static func finalizeRenderCommand(
        _ command: Pass.RenderCommand, pipeline: any MTLRenderPipelineState, invocation: PreparedRenderCommand.Invocation, stages: [Pass.RenderCommand.Stage], attachments: RenderAttachments,
        device: any MTLDevice
    ) throws(RenderingError) -> PreparedRenderCommand {
        try RenderingError.require(pipeline.device === device, .sameDevice)
        try RenderingError.require(command.state.depthStencil.map { $0.device === device } ?? true, .sameDevice)
        let reflection = try reflection(of: pipeline)
        let reflected = stages.map { (stage: $0, bindings: $0.bindings(in: reflection)) }
        try command.sharedArguments.validate(in: reflected.flatMap(\.bindings))
        let arguments = try reflected.map { stage, bindings throws(RenderingError) in
            let bound = try ReflectedArguments(bindings, arguments: command.stageArguments[stage] ?? [:], stages: stage.stages.hazards, device: device, shared: command.sharedArguments)
            return (stage: stage, bindings: bound)
        }
        let usages = arguments.flatMap(\.bindings.usages)
        try PassResourceUsage.validateTextureBindings(usages)
        try RenderingError.require(!StorageIdentity.overlaps(attachments.usages.flatMap(\.storageRegions), usages.flatMap(\.storageRegions)), .disjointStorage)
        let memoryLimit = device.maxThreadgroupMemoryLength
        let objectMemory = arguments.first { $0.stage == .object }?.bindings.threadgroupMemory ?? []
        let allocated = objectMemory.reduce(0) { total, binding in binding.length <= memoryLimit - total ? total + binding.length : memoryLimit + 1 }
        try RenderingError.require(allocated <= memoryLimit, .capacity(allocated, limit: memoryLimit))
        return PreparedRenderCommand(pipeline: pipeline, state: command.state, invocation: invocation, arguments: arguments)
    }

    private static func reflection(of pipeline: any MTLRenderPipelineState) throws(RenderingError) -> MTLRenderPipelineReflection {
        switch pipeline.reflection {
        case let reflection?: reflection
        case nil: throw .unmet(.bindingReflection)
        }
    }

    private func prepareVectorRaster(scene: VectorScene, target: any MTLTexture, ring: FrameRing, library: PipelineLibrary) async throws(RenderingError) -> VectorRasterPass {
        let label = "Vector raster"
        try scene.match(target)
        let background = scene.view.background
        let descriptor = MTL4RenderPassDescriptor.color(
            target, load: .clear, clear: MTLClearColorMake(Double(background.x * background.w), Double(background.y * background.w), Double(background.z * background.w), Double(background.w)))
        let render = Pass.Render(descriptor: descriptor, label: label)
        let attachments = try render.attachments(on: device)
        async let resolve = Result { () async throws(RenderingError) in try await library.pipeline(for: .vector(into: attachments.colorFormats.map { .init($0) }, sampleCount: attachments.sampleCount))
        }
        let buffers = try await scene.makeBuffers(frameRing: ring, pipelineLibrary: library)
        return VectorRasterPass(render: render, attachments: attachments, pipeline: try await resolve.get(), buffers: buffers)
    }

    // --- [COMPUTE]

    private static func finalizeCompute(
        _ pipeline: any MTLComputePipelineState, name: String, arguments: [Pass.Binding: Pass.Argument], grid statedGrid: Pass.Grid?, device: any MTLDevice
    ) throws(RenderingError) -> PreparedPass {
        try RenderingError.require(pipeline.device === device, .sameDevice)
        let reflection = try reflected(pipeline.reflection?.bindings)
        let bound = try ReflectedArguments(reflection, arguments: arguments, stages: .dispatch, device: device)
        try PassResourceUsage.validateTextureBindings(bound.usages)
        let grid: Pass.Grid
        switch statedGrid {
        case let stated?: grid = stated
        case nil:
            let outputs = bound.bindings.lazy.compactMap { binding -> (index: Int, texture: any MTLTexture)? in
                switch binding.value {
                case .textures(let textures) where textures.count == 1 && binding.usages.first?.access.writeStages.contains(.dispatch) == true: textures[0].map { (binding.index, $0) }
                default: nil
                }
            }
            switch outputs.min(by: { first, second in first.index < second.index })?.texture {
            case let texture?: grid = .threads(MTLSize(width: texture.width, height: texture.height, depth: texture.textureType == .type3D ? texture.depth : texture.arrayLength))
            case nil: throw .unmet(.requiredInput)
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
            case .indirectThreadgroups(let buffer, let offset, _):
                try { () throws(RenderingError) in
                    try RenderingError.require(buffer.device === device, .sameDevice)
                    return (
                        try Self.threadgroupSize(for: grid, pipeline: pipeline),
                        try PassResourceUsage(
                            buffer: buffer, offset: offset, length: MemoryLayout<MTLDispatchThreadgroupsIndirectArguments>.size, access: .read(stages: .dispatch),
                            alignment: MemoryLayout<MTLDispatchThreadgroupsIndirectArguments>.alignment)
                    )
                }()
            case .threads, .threadgroups, .cooperative: (try Self.threadgroupSize(for: grid, pipeline: pipeline), nil)
            }
        let memoryLimit = device.maxThreadgroupMemoryLength
        let dynamicMemory = bound.threadgroupMemory.reduce(pipeline.staticThreadgroupMemoryLength) { total, binding in binding.length <= memoryLimit - total ? total + binding.length : memoryLimit + 1
        }
        try RenderingError.require(dynamicMemory <= memoryLimit, .capacity(dynamicMemory, limit: memoryLimit))
        return .dispatch(Dispatch(name: name, pipeline: pipeline, arguments: bound, grid: grid, group: group, indirectUsage: indirectUsage))
    }

    package static func threadgroupSize(for grid: Pass.Grid, pipeline: any MTLComputePipelineState) throws(RenderingError) -> MTLSize {
        let limit = pipeline.device.maxThreadsPerThreadgroup
        let maximum = pipeline.maxTotalThreadsPerThreadgroup
        let required = pipeline.requiredThreadsPerThreadgroup
        let requiresGroup = positive(required)
        let (extent, group): (MTLSize, MTLSize)
        switch grid {
        case .threads(let threads, let stated):
            try RenderingError.require(isCountable(threads), .parameters)
            try RenderingError.require(
                !requiresGroup || (threads.width.isMultiple(of: required.width) && threads.height.isMultiple(of: required.height) && threads.depth.isMultiple(of: required.depth)), .parameters)
            let width = min(pipeline.threadExecutionWidth, maximum, limit.width)
            let height = min(threads.height, maximum / max(width, 1), limit.height)
            extent = threads
            group = stated ?? (requiresGroup ? required : MTLSize(width: width, height: height, depth: 1))
        case .threadgroups(let groups, let threads):
            try RenderingError.require(isCountable(groups, by: threads), .parameters)
            (extent, group) = (groups, threads)
        case .cooperative(let groups, let simdgroups):
            let width = pipeline.threadExecutionWidth
            try RenderingError.require(simdgroups > 0 && simdgroups <= maximum / width, .parameters)
            extent = groups
            group = MTLSize(width: simdgroups * width, height: 1, depth: 1)
            try RenderingError.require(isCountable(groups, by: group), .parameters)
        case .indirectThreadgroups(_, _, let threads):
            try RenderingError.require(threads != nil || requiresGroup, .parameters)
            (extent, group) = (MTLSize(width: 1, height: 1, depth: 1), threads ?? required)
        case .indirect: (extent, group) = (MTLSize(width: 1, height: 1, depth: 1), MTLSize(width: 1, height: 1, depth: 1))
        }
        let matches = !requiresGroup || (group.width, group.height, group.depth) == (required.width, required.height, required.depth)
        return switch group {
        case let group where matches && positive(extent) && validGroup(group, total: maximum, limit: limit): group
        default: throw .unmet(.parameters)
        }
    }

    static func isCountable(_ extent: MTLSize, by group: MTLSize = MTLSize(width: 1, height: 1, depth: 1)) -> Bool {
        zip([extent.width, extent.height, extent.depth], [group.width, group.height, group.depth]).allSatisfy { count, threads in count > 0 && threads > 0 && count <= maximumCount / threads }
    }

    private static func positive(_ size: MTLSize) -> Bool { size.width > 0 && size.height > 0 && size.depth > 0 }

    private static func validGroup(_ size: MTLSize, total: Int, limit: MTLSize) -> Bool {
        positive(size) && size.width <= limit.width && size.height <= limit.height && size.depth <= limit.depth && size.width <= total / size.height / size.depth
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLSize { fileprivate var count: Double { Double(width) * Double(height) * Double(depth) } }

extension PassGraph {
    public mutating func encode(_ pass: Pass, using library: PipelineLibrary? = nil, bundle: ShaderBundle? = nil, label: String? = nil) throws(RenderingError) {
        try encode([pass], using: library, bundle: bundle, label: label)
    }

    public mutating func encode(_ passes: [Pass], using library: PipelineLibrary? = nil, bundle: ShaderBundle? = nil, label: String? = nil) throws(RenderingError) {
        try Renderer.encode(passes, into: &self, using: library, bundle: bundle, label: label)
    }
}
