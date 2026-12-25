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
internal import VectorLayout

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private func rectangleSegments(x: Float, y: Float, width: Float, height: Float) -> [VectorSegment] {
    let corners = [SIMD2(x, y), SIMD2(x + width, y), SIMD2(x + width, y + height), SIMD2(x, y + height)]
    return zip(corners, Array(corners.dropFirst()) + [corners[0]]).map { start, end in .line(start, end) }
}

private func rectangleScene(width: UInt32, height: UInt32) -> VectorScene {
    VectorGeometry.buildScene(paths: [VectorPath(segments: rectangleSegments(x: 5, y: 2, width: 11, height: 4), fillColor: .one)], viewportWidth: width, viewportHeight: height)
}

private struct GrownColor: BitwiseCopyable {
    let color: SignalColor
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
    expectNoDifference(PipelineArchives(of: .rendering, in: folder).load { url in try? device.makeArchive(url: url) }.count, 2)
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu, .serialized) struct MetalPipelineHardwareTests {
    @Test func refusesARecordGrownByOneFieldBeforeItsShaderReadsIt() async throws {
        let device = try GPU.current.device
        let pipeline = try await PipelineLibrary(device: device).pipeline(for: ComputeRequest("signal_color"))
        let bindings = try #require(pipeline.reflection?.bindings)
        #expect(zip(bindings, pipeline.reflection?.bindings ?? []).allSatisfy { first, second in first === second }, "Metal makes new bindings per read, so no layout is ever found again")
        let grown = GrownColor(color: SignalColor(color: .zero), seed: 0)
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

    // --- [VECTORS]

    @Test func aRepaintedSceneMakesNothingAnewButItsColors() async throws {
        let device = try GPU.current.device
        let library = try PipelineLibrary(device: device)
        let ring = try FrameRing(device: device)
        let scene = rectangleScene(width: 64, height: 64)
        let first = try await scene.makeBuffers(frameRing: ring, pipelineLibrary: library)
        let second = try await scene.painted { _, _ in (.init(SIMD4(0, 1, 0, 1)), .init(.zero), .normal) }.makeBuffers(frameRing: ring, pipelineLibrary: library)
        let replaced = zip(first.resolveBuffers, second.resolveBuffers).filter { old, new in old !== new }.map { old, _ in ObjectIdentifier(old) }
        #expect(replaced == [ObjectIdentifier(first.geometry.uniforms), ObjectIdentifier(first.geometry.primitives)])
    }

    @Test func buffersOfOneRingAreRefusedByAnother() async throws {
        let device = try GPU.current.device
        let (ring, other) = (try FrameRing(device: device), try FrameRing(device: device))
        let target = try device.output(.rgba8, 64, 64)
        let scene = rectangleScene(width: 64, height: 64)
        let buffers = try await scene.makeBuffers(frameRing: ring, pipelineLibrary: PipelineLibrary(device: device))
        await #expect(throws: RenderingError.unmet(.sameQueue)) { try await other.submit { graph throws(RenderingError) in _ = try buffers.bindResolve(output: target, into: &graph) } }
    }

    @Test func bothRoutesFillAPathWithThePictureBehindIt() async throws {
        let device = try GPU.current.device
        let picture = try device.texture(.rgba32, 24, 8) { x, _ in SIMD4<Float>(Float(x) / 8, 0, 0, 0.5) }
        let scene = rectangleScene(width: 24, height: 8).painted { _, _ in (.init(image: picture), .init(.zero), .normal) }
        let compute = try device.output(.rgba16, 24, 8, usage: [.shaderRead, .shaderWrite])
        let raster = try device.output(.rgba16, 24, 8, usage: [.shaderRead, .renderTarget])
        try #require(!scene.prefersRaster(compute))
        try #require(scene.prefersRaster(raster))
        _ = try await Renderer.shared(for: device).run([.vector(scene, into: compute), .vector(scene, into: raster)])
        let expected = Raster<SIMD4<Float16>>(width: 24, height: 8) { x, y in (5..<16).contains(x) && (2..<6).contains(y) ? SIMD4<Float16>(Float16(x) / 8, 0, 0, 0.5) : .zero }
        expectNoDifference(try compute.raster(.rgba16).snapped(to: expected, within: 0.002), expected)
        expectNoDifference(try raster.raster(.rgba16).snapped(to: expected, within: 0.002), expected)
    }

    @Test func aPictureIsNotPaintedIntoItself() async throws {
        let device = try GPU.current.device
        let picture = try device.output(.rgba8, 24, 8)
        let scene = rectangleScene(width: 24, height: 8).painted { _, _ in (.init(image: picture), .init(.zero), .normal) }
        await #expect(throws: RenderingError.unmet(.disjointStorage)) { try await Renderer.shared(for: device).run([.vector(scene, into: picture)]) }
    }

    @Test func vectorResolveMatchesEvenOddHoleAndNestedClipWithMultiplyAcrossPartialTiles() async throws {
        let device = try GPU.current.device
        let library = try PipelineLibrary(device: device)
        let ring = try FrameRing(device: device)
        let pipeline = try await library.pipeline(for: ComputeRequest("vector_resolve_compute"))
        let width = 43
        let height = 29
        let scene = VectorGeometry.buildScene(
            paths: [
                VectorPath(segments: rectangleSegments(x: 2, y: 2, width: 33, height: 23), fillColor: SIMD4(0.8, 0.5, 0.25, 1)),
                VectorPath(
                    segments: rectangleSegments(x: 4, y: 3, width: 29, height: 21) + rectangleSegments(x: 12, y: 8, width: 9, height: 8), fillColor: SIMD4(0.25, 0.8, 0.5, 1), fillRule: .evenOdd,
                    blendMode: .multiply,
                    clips: [
                        VectorClip(segments: rectangleSegments(x: 6, y: 4, width: 23, height: 18), opacity: 0.5),
                        VectorClip(segments: rectangleSegments(x: 9, y: 6, width: 18, height: 14), opacity: 0.5)
                    ])
            ], viewportWidth: UInt32(width), viewportHeight: UInt32(height), configuration: .init(tileSize: 8))
        let buffers = try await scene.makeBuffers(frameRing: ring, pipelineLibrary: library)
        let texture = try device.output(.rgba8, width, height)
        let ticket = try await ring.submit { graph throws(RenderingError) in
            let table = try buffers.bindResolve(output: texture, into: &graph)
            try graph.computePass(usages: buffers.reads + [PassResourceUsage(resource: texture, access: .write(stages: .dispatch))]) { pass in
                pass.setComputePipelineState(pipeline)
                pass.setArgumentTable(table)
                pass.encoder.dispatchThreads(threadsPerGrid: MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
            }
        }
        let completion = try await ring.awaitCompletion(ticket)
        try #require(completion.error == nil)
        let expected = Raster<SIMD4<UInt8>>(width: width, height: height) { x, y in
            let backdrop = (2..<35).contains(x) && (2..<25).contains(y)
            let clipIntersection = (9..<27).contains(x) && (6..<20).contains(y)
            let hole = (12..<21).contains(x) && (8..<16).contains(y)
            return backdrop ? (clipIntersection && !hole ? SIMD4(166, 121, 56, 255) : SIMD4(204, 128, 64, 255)) : .zero
        }
        let renderTarget = try device.output(.rgba8, width, height, usage: [.shaderRead, .renderTarget])
        try #require(scene.prefersRaster(renderTarget))
        let renderer = try Renderer.shared(for: device)
        _ = try await renderer.run { Pass.vector(scene, into: renderTarget) }
        try texture.raster(.rgba8).expect(matches: expected, within: 2, "Compute route")
        try renderTarget.raster(.rgba8).expect(matches: expected, within: 2, "Raster route")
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
        let direct = try await library.pipeline(for: ComputeRequest("transport_accumulate"))
        let indirect = try await library.pipeline(for: ComputeRequest("transport_accumulate", supportsIndirectCommands: true))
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

    @Test func aFunctionTheLibraryLacksIsNamed() async throws {
        let library = try PipelineLibrary(device: GPU.current.device)
        await #expect(throws: RenderingError.functionNotFound(["missing"])) { try await library.pipeline(for: ComputeRequest("missing")) }
        await #expect(throws: RenderingError.functionNotFound(["missing"])) { try await library.machineLearningPipeline(functionName: "missing") }
    }

    @Test func anArchiveHoldsThePipelinesThatWereMade() async {
        await #expect(processExitsWith: .success) {
            try await GPU.withoutShaderValidation { gpu in
                try await TemporaryFolder.provide(.temporaryDirectory) { folder in try await expectArchiveHoldsWhatWasMade(on: gpu.device, in: folder.url) }
            }
        }
    }

    @Test(.temporaryFolder, arguments: [Array("no archive".utf8), [], [0xCB, 0xFE, 0xBA, 0xBE, 0, 0, 0, 2]] as [[UInt8]]) func drawsWhenItsPipelineArchiveCannotBeRead(_ content: [UInt8]) async throws {
        let folder = try TemporaryFolder.current.url
        let stale = try PipelineArchives(of: .rendering, in: folder).next()
        try Data(content).write(to: stale)
        let library = try Renderer(device: GPU.current.device, pipelineArchive: folder).pipelineLibrary()
        _ = try await library.pipeline(for: ComputeRequest("signal_color"))
        #expect(!FileManager.default.fileExists(atPath: stale.path(percentEncoded: false)))
    }

    @Test func eachRunAddsItsPipelinesToTheArchivesOfTheRunsBefore() async {
        await #expect(processExitsWith: .success) {
            try await GPU.withoutShaderValidation { gpu in
                try await TemporaryFolder.provide(.temporaryDirectory) { folder in try await expectArchiveOfEachRun(on: gpu.device, in: folder.url) }
            }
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
