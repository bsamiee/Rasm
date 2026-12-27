internal import CustomDump
internal import Encoding
internal import Fixtures
internal import Foundation
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import MetalFX
internal import ShadingLayout
internal import Tagged
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private struct GrownColor: BitwiseCopyable {
    let color: Signal_color
    let seed: UInt32
}

private func expectArchiveHoldsWhatWasMade(on device: any MTLDevice, in folder: URL) async throws {
    let library = try PipelineLibrary(device: device, capture: .captureBinaries)
    _ = try await library.pipeline(for: ComputeRequest("signal_color"))
    let url = folder.appending(path: "captured.metallib")
    try await library.serializeArchive(to: url)
    let archive = try device.makeArchive(url: url)
    func stored(_ name: String) throws -> any MTLComputePipelineState {
        let function = MTL4LibraryFunctionDescriptor()
        (function.library, function.name) = (library.library, name)
        let descriptor = MTL4ComputePipelineDescriptor()
        descriptor.computeFunctionDescriptor = function
        descriptor.options = MTL4PipelineOptions(reflection: PipelineLibrary.bindingReflection)
        return try archive.makeComputePipelineState(descriptor: descriptor)
    }
    #expect(throws: Never.self) { try stored("signal_color") }
    #expect(throws: (any Error).self, "A pipeline nobody asked for came out of the archive") { try stored(TimestampPrimer.functionName) }
}

private func expectArchiveOfEachRun(on device: any MTLDevice, in folder: URL) async throws {
    let (picture, output) = (try device.output(.rgba8, 4, 4), try device.output(.rgba8, 4, 4))
    let first = try Renderer(device: device, pipelineArchive: folder)
    try await first.prepare(ImagePresentation().passes(picture, into: output))
    try await first.flushPipelineArchive()
    let second = try Renderer(device: device, pipelineArchive: folder)
    _ = try await second.pipelineLibrary().pipeline(for: .vector(into: [.init(.bgra8Unorm)]))
    try await second.flushPipelineArchive()
    expectNoDifference(PipelineArchives(of: .rendering, in: folder, device: device).load { url in try? device.makeArchive(url: url) }.count, 2)
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu, .serialized) struct MetalPipelineHardwareTests {
    @Test func refusesARecordGrownByOneFieldBeforeItsShaderReadsIt() async throws {
        let device = try GPU.current.device
        let pipeline = try await PipelineLibrary(device: device).pipeline(for: ComputeRequest("signal_color"))
        let bindings = try #require(pipeline.reflection?.bindings)
        #expect(zip(bindings, pipeline.reflection?.bindings ?? []).allSatisfy { first, second in first === second }, "Metal makes new bindings per read, so no layout is ever found again")
        let grown = GrownColor(color: Signal_color(color: .zero), seed: 0)
        #expect(throws: RenderingError.unmet(.recordSize(binding: "parameters", host: 20, shader: 16))) {
            try ReflectedArguments(bindings.filter { $0.type == .buffer && $0.index == 0 }, arguments: [.buffer(0): .value(grown)], stages: .dispatch, device: device)
        }
    }

    @Test func readsTheDigestOfItsOwnLibrary() throws {
        let names = try PipelineLibrary.loadEffectsLibrary(device: GPU.current.device).functionNames
        #expect(ShaderBundle.refusal(of: names, for: shaderInterfaceDigest) == nil)
        #expect(ShaderBundle.refusal(of: names, for: shaderInterfaceDigest ^ 1) != nil)
    }

    @Test func aFunctionIsUnusedUntilAPipelineIsMadeOfIt() async throws {
        let library = try PipelineLibrary(device: GPU.current.device)
        #expect(library.unusedFunctionNames.contains("signal_color"))
        _ = try await library.pipeline(for: ComputeRequest("signal_color"))
        #expect(!library.unusedFunctionNames.contains("signal_color"))
    }

    // --- [EVENTS]

    @Test func aFrameIsSentAfterTheEventItWaitsForAndSignalsTheNext() async throws {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device)
        let event = try #require(device.makeSharedEvent())
        let source = try device.buffer([UInt32(0)])
        let target = try device.buffer([UInt32(0)])
        let executor = ManualExecutor()
        let frame = Task(executorPreference: executor) {
            try await ring.submit(waitingFor: [QueueEventWait(event: event, value: 1)], signaling: [QueueEventSignal(event: event, value: 2)]) { graph throws(RenderingError) in
                try graph.computePass { pass in pass.copy(from: source, sourceOffset: 0, to: target, destinationOffset: 0, size: 4) }
            }.completion()
        }
        executor.runUntilIdle()
        #expect(ring.inFlightCount == 0)
        unsafe source.contents().storeBytes(of: 0xA7A7_A7A7, as: UInt32.self)
        event.signaledValue = 1
        executor.release()
        _ = try await frame.value
        _ = try await ring.submit(waitingFor: [QueueEventWait(event: event, value: 2)]) { _ in }.completion()
        let copied = try target.values(UInt32.self, count: 1)
        #expect(copied == [0xA7A7_A7A7])
    }

    @Test func aFrameGivesUpOnAnEventNobodySignals() async throws {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device)
        let event = try #require(device.makeSharedEvent())
        await #expect(throws: RenderingError.dependencyTimedOut(1)) { try await ring.submit(waitingFor: [QueueEventWait(event: event, value: 1, timeout: .milliseconds(1))]) { _ in } }
    }

    // --- [PASSES]

    @Test func aBarrierBehindTheFragmentsOfItsOwnPassIsRefused() async throws {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device)
        let target = try device.output(.rgba8, 16, 16)
        await #expect(throws: RenderingError.unmet(.encoderStages([.vertex, .object, .mesh]))) {
            try await ring.submit { graph throws(RenderingError) in
                try graph.renderPass(descriptor: .color(target, load: .dontCare)) { pass throws(RenderingError) in try pass.barrier(afterEncoderStages: .fragment, beforeEncoderStages: .fragment) }
            }
        }
    }

    @Test func aPrimedPassIsTimed() async throws {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device)
        let primer = try await PipelineLibrary(device: device).makeTimestampPrimer()
        let heap = try CounterHeapPool(device: device).acquire()
        let submission = try await ring.submit { graph throws(RenderingError) in
            try graph.computePass { pass in
                primer.prime(pass.encoder)
                pass.writeTimestamp(counterHeap: heap, index: 0)
                primer.prime(pass.encoder)
                pass.writeTimestamp(counterHeap: heap, index: 1)
            }
        }
        _ = try await ring.awaitCompletion(submission)
        let stamps = try #require(try heap.resolveCounterRange(0..<2))
        #expect(!TimestampPrimer.deduplicatedTicks(from: stamps).isEmpty)
    }

    // --- [PIPELINES]

    @Test func callersAtOnceShareOnePipeline() async throws {
        let library = try PipelineLibrary(device: GPU.current.device)
        let pipelines: [any MTLComputePipelineState] = try await withThrowingTaskGroup(of: (any MTLComputePipelineState).self) { group in
            (0..<8).forEach { _ in group.addTask { try await library.pipeline(for: ComputeRequest("signal_color")) } }
            return try await group.reduce(into: []) { pipelines, pipeline in pipelines.append(pipeline) }
        }
        #expect(Set(pipelines.map(ObjectIdentifier.init)).count == 1)
    }

    @Test func aPipelineSupportsIndirectCommandsOnlyWhereAsked() async throws {
        let library = try PipelineLibrary(device: GPU.current.device)
        let direct = try await library.pipeline(for: ComputeRequest("row_runs"))
        let indirect = try await library.pipeline(for: ComputeRequest("row_runs", supportsIndirectCommands: true))
        #expect([direct, indirect].map(\.supportIndirectCommandBuffers) == [false, true])
    }

    @Test func aPipelineIsSpecializedOnceForEachBlendMode() async throws {
        let library = try PipelineLibrary(device: GPU.current.device)
        func present(_ attachment: RenderRequest.Attachment) -> RenderRequest { RenderRequest(.vertex("present_vertex"), fragment: "present_fragment", attachments: [attachment]) }
        let base = try await library.pipeline(for: present(.unspecialized))
        let first = try await library.pipeline(for: present(.init(.bgra8Unorm, blend: .premultipliedAlpha)), specializing: base)
        let additive = try await library.pipeline(for: present(.init(.bgra8Unorm, blend: .additive)), specializing: base)
        let again = try await library.pipeline(for: present(.init(.bgra8Unorm, blend: .premultipliedAlpha)), specializing: base)
        #expect(first === again)
        #expect(first !== additive)
    }

    @Test func aBindingTheShaderDeclaresOtherwiseIsRefusedBeforeAnyCommand() async throws {
        let device = try GPU.current.device
        let renderer = try Renderer(device: device)
        let (output, input) = (try device.output(.rgba8, 4, 4), try device.output(.rgba8, 4, 4))
        let record = Adaptive_sharpen_parameters()
        func submitted(_ buffers: [Pass.Binding: Pass.Argument], reading input: any MTLTexture) async throws {
            let textures: [Pass.Binding: Pass.Argument] = [.texture(0): .texture(output), .texture(1): .texture(input)]
            _ = try await renderer.run([Pass("adaptive_sharpen", bindings: textures.merging(buffers) { $1 }, library: .rendering)])
        }
        await #expect(throws: RenderingError.self, "A buffer its shader reads was missing") { try await submitted([:], reading: input) }
        await #expect(throws: RenderingError.unmet(.argument(.buffer(5)))) { try await submitted([.buffer(0): .value(record), .buffer(5): .value(record)], reading: input) }
        await #expect(throws: RenderingError.unmet(.disjointStorage)) { try await submitted([.buffer(0): .value(record)], reading: output) }
    }

    @Test func aPipelineIsReusedOnlyWhereEverySettingAgrees() async throws {
        let library = try PipelineLibrary(device: GPU.current.device)
        func presenting(_ format: MTLPixelFormat = .bgra8Unorm, _ blend: PipelineBlendMode = .premultipliedAlpha, constants: FunctionConstants = [:]) async throws -> ObjectIdentifier {
            ObjectIdentifier(try await library.pipeline(for: RenderRequest(.vertex("present_vertex"), fragment: "present_fragment", attachments: [.init(format, blend: blend)], constants: constants)))
        }
        let first = try await presenting()
        let others = try await [presenting(), presenting(constants: FunctionConstants()), presenting(.rgba16Float), presenting(.bgra8Unorm, .additive)]
        expectNoDifference(others.map { $0 == first }, [true, true, false, false])
    }

    @Test func aFunctionTheLibraryLacksIsNamed() async throws {
        let library = try PipelineLibrary(device: GPU.current.device)
        await #expect(throws: RenderingError.functionNotFound(["missing"])) { try await library.pipeline(for: ComputeRequest("missing")) }
        await #expect(throws: RenderingError.functionNotFound(["missing"])) { try await library.machineLearningPipeline(functionName: "missing") }
    }

    @Test func anArchiveHoldsThePipelinesThatWereMade() async {
        await #expect(processExitsWith: .success) {
            try await GPU.withoutShaderValidation { gpu in try await TemporaryFolder.provide(.temporaryDirectory) { folder in try await expectArchiveHoldsWhatWasMade(on: gpu.device, in: folder.url) }
            }
        }
    }

    @Test(.temporaryFolder, arguments: [Array("no archive".utf8), [], [0xCB, 0xFE, 0xBA, 0xBE, 0, 0, 0, 2]] as [[UInt8]]) func drawsWhenItsPipelineArchiveCannotBeRead(_ content: [UInt8]) async throws
    {
        let folder = try TemporaryFolder.current.url
        let device = try GPU.current.device
        let stale = try PipelineArchives(of: .rendering, in: folder, device: device).next()
        try Data(content).write(to: stale)
        let library = try Renderer(device: device, pipelineArchive: folder).pipelineLibrary()
        _ = try await library.pipeline(for: ComputeRequest("signal_color"))
        #expect(!FileManager.default.fileExists(atPath: stale.path(percentEncoded: false)))
    }

    @Test func eachRunAddsItsPipelinesToTheArchivesOfTheRunsBefore() async {
        await #expect(processExitsWith: .success) {
            try await GPU.withoutShaderValidation { gpu in try await TemporaryFolder.provide(.temporaryDirectory) { folder in try await expectArchiveOfEachRun(on: gpu.device, in: folder.url) } }
        }
    }

    @Test(.gpu("ray tracing", isMet: { $0.supportsRaytracing })) func buildsAndRefitsAStructureInOneSubmissionAndCompactsIt() async throws {
        let device = try GPU.current.device
        let renderer = try Renderer(device: device)
        let corners: [SIMD3<Float>] = [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)]
        let points = try device.buffer(copying: corners.span)
        let triangle = MTL4AccelerationStructureTriangleGeometryDescriptor()
        triangle.vertexBuffer = MTL4BufferRange(bufferAddress: points.gpuAddress, length: UInt64(points.length))
        triangle.vertexStride = MemoryLayout<SIMD3<Float>>.stride
        triangle.vertexFormat = .float3
        triangle.triangleCount = 1
        let descriptor = MTL4PrimitiveAccelerationStructureDescriptor()
        descriptor.geometryDescriptors = [triangle]
        descriptor.usage = .refit
        var built: (any MTLAccelerationStructure)?
        let submission = try await renderer.offscreen.submit { graph throws(RenderingError) in
            let structure = try graph.build(descriptor, reading: [points])
            try graph.refit(structure, to: descriptor, reading: [points])
            built = structure
        }
        _ = try await submission.completion()
        let structure = try #require(built)
        let compact = try await renderer.compacted(structure)
        #expect((1...structure.size).contains(compact.size))
    }

    @Test func refusesTheSubmissionOfAnotherRing() async throws {
        let device = try GPU.current.device
        let (ring, other) = (try FrameRing(device: device), try FrameRing(device: device))
        let submission = try await ring.submit { _ in }
        await #expect(throws: RenderingError.unmet(.sameRing)) { try await other.awaitCompletion(submission) }
        _ = try await ring.awaitCompletion(submission)
    }

    @Test func counterHeapPoolRejectsDoubleReleaseAtHardwareCap() throws {
        let device = try GPU.current.device
        let configuration = CounterHeapPool.Configuration.standard
        let pool = CounterHeapPool(device: device, configuration: configuration)
        var acquired = try (0..<configuration.maxLiveHeaps).map { _ in try pool.acquire() }
        expectNoDifference(pool.liveCount, configuration.maxLiveHeaps)
        #expect(throws: RenderingError.self) { _ = try pool.acquire() }
        let popped = acquired.popLast()
        let first = try #require(popped)
        pool.release(first)
        pool.release(first)
        let recycled = try pool.acquire()
        #expect(recycled === first)
        #expect(throws: RenderingError.self) { _ = try pool.acquire() }
        pool.release(recycled)
        acquired.forEach(pool.release)
    }

    @Test(.gpu("MetalFX spatial scaling", isMet: { MTLFXSpatialScalerDescriptor.supportsMetal4FX($0) })) func metalFXReadsNewInputAndMakesScaledPixelsVisibleToNextPass() async throws {
        let device = try GPU.current.device
        let ring = try FrameRing(device: device)
        let descriptor = MTLFXSpatialScalerDescriptor()
        descriptor.colorTextureFormat = .rgba8Unorm
        descriptor.outputTextureFormat = .rgba8Unorm
        descriptor.inputWidth = 32
        descriptor.inputHeight = 32
        descriptor.outputWidth = 64
        descriptor.outputHeight = 64
        descriptor.colorProcessingMode = .linear
        let compiler = try device.makeCompiler(descriptor: MTL4CompilerDescriptor())
        let scaler = try #require(descriptor.makeSpatialScaler(device: device, compiler: compiler))

        let uniform = SIMD4<UInt8>(51, 153, 204, 255)
        let source = try device.texture(.rgba8, descriptor.inputWidth, descriptor.inputHeight) { _, _ in uniform }
        let input = try device.output(.rgba8, source.width, source.height, usage: scaler.colorTextureUsage, storage: .private)
        let output = try device.output(.rgba8, descriptor.outputWidth, descriptor.outputHeight, usage: scaler.outputTextureUsage, storage: .private)
        let readback = try device.output(.rgba8, output.width, output.height)

        scaler.colorTexture = input
        scaler.outputTexture = output
        scaler.inputContentWidth = input.width
        scaler.inputContentHeight = input.height

        let ticket = try await ring.submit { graph throws(RenderingError) in
            graph.residency.retain(input)
            graph.residency.retain(output)
            try graph.computePass(usages: [PassResourceUsage(resource: input, access: .write(stages: .blit))]) { pass in pass.copy(from: source, to: input) }
            try graph.encode(scaler)
            try graph.computePass(usages: [PassResourceUsage(resource: output, access: .read(stages: .blit))]) { pass in pass.copy(from: output, to: readback) }
        }
        let completion = try await ring.awaitCompletion(ticket)
        try #require(completion.error == nil)
        let pixels = try readback.raster(.rgba8).values
        let mismatch = pixels.firstIndex { $0.maximumDifference(from: uniform) > 3 }.map { index in
            "First out-of-tolerance scaled texel at (\(index % readback.width), \(index / readback.width)) was \(pixels[index]), expected \(uniform)"
        }
        #expect(mismatch == nil)
    }
}
