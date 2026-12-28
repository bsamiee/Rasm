internal import Algorithms
internal import Concurrency
public import Foundation
@unsafe @preconcurrency public import Metal
public import QuartzCore
internal import Synchronization
internal import VectorLayout

// --- [TYPES] ---------------------------------------------------------------------------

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
    private let libraries = Mutex<[ShaderBundle: (library: PipelineLibrary, archives: PipelineArchives?)]>([:])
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
                let renderer = try Renderer(device: device, pipelineArchive: PipelineArchives.sharedDirectory)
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
            case let entry?: return entry.library
            case nil:
                let archives = pipelineArchive.map { folder in PipelineArchives(of: key, in: folder, device: device) }
                let library = try PipelineLibrary(
                    device: device, bundle: key, capture: archives == nil ? [] : .captureBinaries, lookupArchives: archives?.load { url in try? device.pipelineArchive(at: url) } ?? [])
                libraries[key] = (library, archives)
                return library
            }
        }
    }

    fileprivate func pipelineLibrary(for source: Pass.Library?, bundle: ShaderBundle?) throws(RenderingError) -> PipelineLibrary {
        switch source {
        case .rendering?: return try pipelineLibrary()
        case .bundle(let owner)?: return try pipelineLibrary(bundle: owner)
        case .pipeline(let library)?:
            try RenderingError.require(library.device === device, .sameDevice)
            return library
        case nil: return try pipelineLibrary(bundle: bundle)
        }
    }

    public func flushPipelineArchive() async throws(RenderingError) {
        let flushes = libraries.withLock { libraries in libraries.values.compactMap { entry in entry.archives.map { (entry.library, $0) } } }
        _ = try await flushes.concurrentMap(maxConcurrent: 1) { library, archives async throws(RenderingError) in try await library.flushArchive(to: archives) }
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
        let transients = ring.transients.lease()
        let passes = try await prepared(passes, on: ring, bundle: bundle, transients: transients)
        let works = passes.map(\.work)
        try await ring.waitForEvents(waitingFor)
        return try await ring.inTurn { () async throws(RenderingError) in
            func send(_ command: Range<Int>, _ request: SubmissionRequest) async throws(RenderingError) -> GPUSubmission {
                let request = paced(request, works: works[command])
                return try await PipelineWaits.retrying { compiling async throws(RenderingError) in
                    try await ring.waitingForMemory { () async throws(RenderingError) in
                        try await ring.submit(request) { graph throws(RenderingError) in
                            try validate()
                            graph.retain(object: transients)
                            try compiling.collecting { () throws(RenderingError) in try Self.encode(Array(passes[command]), into: &graph, label: label, measured: measurePasses) }
                            try validate()
                        }
                    }
                }
            }
            var earlier: [GPUCommitMetrics] = []
            let last = try await pacer.sendUntilLast(of: works[...]) { command throws(RenderingError) in earlier.append(try await send(command, SubmissionRequest(label: label)).completion()) }
            return try await send(last, SubmissionRequest(drawable: drawable, presentation: presentation, label: label, signaling: signaling)).following(earlier)
        }
    }

    package func trySubmit(
        _ passes: [Pass], on ring: FrameRing, bundle: ShaderBundle? = nil, drawable: any CAMetalDrawable, label: String? = nil, validate: () throws(RenderingError) -> Void
    ) throws(RenderingError) -> FrameAttempt {
        try RenderingError.require(ring.device === device, .sameDevice)
        let transients = ring.transients.lease()
        let ready = try prepare(passes, history: ring.history, bundle: bundle, transients: transients)
        let passes = ready.compactMap(\.self)
        let works = passes.map(\.work)
        return switch passes.count == ready.count && pacer.sendsAtOnce(works) {
        case false: .mustWait
        case true:
            try ring.trySubmit(paced(SubmissionRequest(presentation: .manual, label: label), works: works[...]), drawable: { drawable }) { graph throws(RenderingError) in
                try validate()
                graph.retain(object: transients)
                try PreparedPass.encode(passes, into: &graph, label: label)
                try validate()
            }.map(FrameAttempt.submitted) ?? .skipped
        }
    }

    private func paced(_ request: SubmissionRequest, works: ArraySlice<CommandCosts.Work>) -> SubmissionRequest {
        var request = request
        request.ended = { [pacer] metrics in pacer.record(works, in: metrics.gpuTime) }
        return request
    }

    private static func encode(_ passes: [PreparedPass], into graph: inout PassGraph, label: String?, measured: Bool) throws(RenderingError) {
        switch measured && !passes.isEmpty ? graph.measurePasses(labels: passes.map(\.label)) : nil {
        case let measurements?:
            graph.writeTimestamp(counterHeap: measurements.heap, index: 0)
            _ = try passes.enumerated().map { index, pass throws(RenderingError) in
                try PreparedPass.encode([pass], into: &graph, label: nil)
                graph.writeTimestamp(counterHeap: measurements.heap, index: index + 1)
            }
        case nil: try PreparedPass.encode(passes, into: &graph, label: label)
        }
    }

    // --- [PREPARATION]

    public func prepare(_ passes: [Pass], on ring: FrameRing? = nil, bundle: ShaderBundle? = nil) async throws(RenderingError) {
        let ring = ring ?? offscreen
        _ = try await prepared(passes, on: ring, bundle: bundle, transients: ring.transients.lease())
        try await flushPipelineArchive()
    }

    private func prepare(_ passes: [Pass], history: FrameHistory, bundle: ShaderBundle?, transients: TransientLease) throws(RenderingError) -> [PreparedPass?] {
        try Pass.placing(passes, in: transients.buffer).prepared(on: device, history: history) { source throws(RenderingError) in try pipelineLibrary(for: source, bundle: bundle) }
    }

    private func prepared(_ passes: [Pass], on ring: FrameRing, bundle: ShaderBundle?, transients: TransientLease) async throws(RenderingError) -> [PreparedPass] {
        let ready = try await PipelineWaits.retrying { compiling async throws(RenderingError) in
            try RenderingError.checkCancellation()
            return try compiling.collecting { () throws(RenderingError) in try prepare(passes, history: ring.history, bundle: bundle, transients: transients) }
        }
        let immediate = ready.compactMap(\.self)
        return switch immediate.count {
        case passes.count: immediate
        default:
            try await Array(zip(passes, ready)).concurrentMap { [self] entry async throws(RenderingError) in
                let (pass, ready) = entry
                return switch ready {
                case let ready?: [ready]
                case nil: try await prepareAwaited(pass.operation, on: ring, bundle: bundle, transients: transients)
                }
            }.flatMap(\.self)
        }
    }

    private func prepareAwaited(_ operation: Pass.Operation, on ring: FrameRing, bundle: ShaderBundle?, transients: TransientLease) async throws(RenderingError) -> [PreparedPass] {
        switch operation {
        case .awaited(let passes): return try await prepared(try await passes(self, ring), on: ring, bundle: bundle, transients: transients)
        case .model(let name, let arguments, let dimensions, let source):
            return [try await prepareModel(name, arguments: arguments, dimensions: dimensions, library: pipelineLibrary(for: source, bundle: bundle))]
        case .vector(let scene, let target):
            try RenderingError.require(target.device === device, .sameDevice)
            switch target.usage {
            case _ where scene.prefersRaster(target): return [try await prepareRaster(scene, into: target, on: ring)]
            case let usage where usage.contains(.shaderWrite): return [try await prepareResolve(scene, into: target, on: ring)]
            default: throw .unmet(.textureUsage(.shaderWrite))
            }
        default: throw .unmet(.parameters)
        }
    }

    private func prepareModel(_ name: String, arguments: [Pass.Binding: Pass.Argument], dimensions: [Int: [Int]], library: PipelineLibrary) async throws(RenderingError) -> PreparedPass {
        let bindings: [any MTLBinding] =
            switch library.library.reflection(functionName: name) {
            case let reflection?: reflection.bindings
            case nil: try await library.machineLearningPipeline(functionName: name, inputDimensions: dimensions).reflection.bindings(\.bindings)
            }
        let shapes = bindings.compactMap { binding -> (index: Int, actual: [Int], reflected: [Int]?)? in
            switch (binding as? any MTLTensorBinding, binding.access, arguments[binding]) {
            case (let tensor?, .readOnly, .tensor(let input)): (binding.index, input.dimensions.extents, tensor.dimensions?.extents)
            default: nil
            }
        }
        let actual = Dictionary(uniqueKeysWithValues: shapes.map { ($0.index, $0.actual) })
        try RenderingError.require(dimensions.allSatisfy { index, stated in actual[index] == stated }, .parameters)
        let specialized = Dictionary(uniqueKeysWithValues: shapes.filter { $0.reflected != $0.actual }.map { ($0.index, $0.actual) }).merging(dimensions) { _, stated in stated }
        let pipeline = try await library.machineLearningPipeline(functionName: name, inputDimensions: specialized)
        let bound = try ReflectedArguments(pipeline.reflection.bindings(\.bindings), arguments: arguments, stages: .machineLearning, device: device)
        return PreparedPass(name) { graph throws(RenderingError) in
            let table = try bound.makeTable(in: &graph)
            let heap = try graph.slot.transients.intermediates(for: pipeline)
            try graph.machineLearningPass(label: name, usages: bound.usages + [PassResourceUsage(resource: heap, access: .readWrite(stages: .machineLearning))]) { scope in
                scope.setPipelineState(pipeline)
                scope.setArgumentTable(table)
                scope.dispatchNetwork(intermediatesHeap: heap)
            }
        }
    }

    private func prepareResolve(_ scene: VectorScene, into target: any MTLTexture, on ring: FrameRing) async throws(RenderingError) -> PreparedPass {
        let library = try pipelineLibrary()
        let label = "Vector resolve"
        async let resolve = Result { () async throws(RenderingError) in try await library.pipeline(for: .vector(scene.resolveKind)) }
        let buffers = try await scene.makeBuffers(frameRing: ring, pipelineLibrary: library)
        let pipeline = try await resolve.get()
        let threads = MTLSize(width: target.width, height: target.height, depth: 1)
        let group = try Self.threadgroupSize(for: .threads(threads), pipeline: pipeline)
        return PreparedPass(label, filling: target) { graph throws(RenderingError) in
            let bound = try buffers.bindResolve(output: target, into: &graph)
            try graph.computePass(label: label, usages: bound.usages) { scope in
                scope.setComputePipelineState(pipeline)
                bound.tables.enumerated().forEach { index, table in
                    (index == 0 ? nil : scope.encoder)?.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    scope.setArgumentTable(table)
                    scope.encoder.dispatchThreads(threadsPerGrid: threads, threadsPerThreadgroup: group)
                }
            }
        }
    }

    private func prepareRaster(_ scene: VectorScene, into target: any MTLTexture, on ring: FrameRing) async throws(RenderingError) -> PreparedPass {
        try scene.match(target)
        let library = try pipelineLibrary()
        let background = scene.view.background
        let color = SIMD4<Double>(background) * SIMD4(SIMD3(repeating: Double(background.w)), 1)
        let descriptor = MTL4RenderPassDescriptor.color(target, load: .clear, clear: MTLClearColorMake(color.x, color.y, color.z, color.w))
        let render = Pass.Render(descriptor: descriptor, label: "Vector raster")
        let attachments = try render.attachments(on: device)
        let request = RenderRequest.vector(into: attachments.colorFormats.map { .init($0) }, sampleCount: attachments.sampleCount)
        async let resolve = Result { () async throws(RenderingError) in try await library.pipeline(for: request) }
        let buffers = try await scene.makeBuffers(frameRing: ring, pipelineLibrary: library)
        let pipeline = try await resolve.get()
        return PreparedPass(render.label, filling: target) { graph throws(RenderingError) in
            let resources = buffers.resolveBuffers
            let table = try graph.argumentTable(buffers: resources.map { .buffer($0) })
            let usages =
                resources.map { PassResourceUsage(resource: $0, access: .read(stages: [.vertex, .fragment])) } + scene.images.map { PassResourceUsage(resource: $0, access: .read(stages: .fragment)) }
            try render.descriptor.withLock { descriptor throws(RenderingError) in
                try graph.renderPass(descriptor: descriptor, label: render.label, outputs: attachments.usages, usages: usages) { scope in
                    scope.setArgumentTable(table, atStages: [.vertex, .fragment])
                    scope.setRenderPipelineState(pipeline)
                    scope.encoder.drawPrimitives(primitiveType: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: buffers.scene.shapes.count)
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [Pass] {
    fileprivate func prepared(on device: any MTLDevice, history: FrameHistory, load: (Pass.Library?) throws(RenderingError) -> PipelineLibrary) throws(RenderingError) -> [PreparedPass?] {
        let attempts = map { pass in Result { () throws(RenderingError) in try PreparedPass(pass.operation, device: device, history: history, load: load) } }
        return try attempts.map { attempt throws(RenderingError) in try attempt.get() }
    }
}

extension PassGraph {
    public mutating func encode(_ pass: Pass, using library: PipelineLibrary? = nil, bundle: ShaderBundle? = nil, label: String? = nil) throws(RenderingError) {
        try encode([pass], using: library, bundle: bundle, label: label)
    }

    public mutating func encode(_ passes: [Pass], using library: PipelineLibrary? = nil, bundle: ShaderBundle? = nil, label: String? = nil) throws(RenderingError) {
        let device = commandQueue.device
        let placed = try Pass.placing(passes) { transient throws(RenderingError) in try buffer(for: transient) }
        let prepared = try placed.prepared(on: device, history: history) { source throws(RenderingError) in
            switch source ?? library.map(Pass.Library.pipeline) {
            case .pipeline(let library)?: library
            case let source: try Renderer.shared(for: device).pipelineLibrary(for: source, bundle: bundle)
            }
        }
        let ready = prepared.compactMap(\.self)
        try RenderingError.require(ready.count == prepared.count, .parameters)
        try PreparedPass.encode(ready, into: &self, label: label)
    }
}
