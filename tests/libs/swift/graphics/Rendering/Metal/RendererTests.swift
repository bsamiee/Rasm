internal import AsyncAlgorithms
internal import CustomDump
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private let shaders = """
    #include <metal_stdlib>
    using namespace metal;

    kernel void inked(texture2d<float, access::write> output [[texture(0)]], constant float2& ink [[buffer(0)]], uint2 at [[thread_position_in_grid]]) { output.write(float4(ink, 0, 1), at); }

    kernel void scaled(
        texture2d<float, access::write> output [[texture(0)]], texture2d<float, access::read> input [[texture(1)]], constant float& gain [[buffer(0)]], uint2 at [[thread_position_in_grid]]) {
        output.write(input.read(at) * gain, at);
    }

    vertex float4 cornered(uint corner [[vertex_id]]) { return float4(corner % 2 == 0 ? -1 : 1, corner < 2 ? -1 : 1, 0, 1); }

    fragment float4 white() { return float4(1); }
    """

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct RendererTests {
    @Test func aBindingTheShaderDeclaresOtherwiseIsRefusedBeforeAnyCommand() async throws {
        let device = try GPU.current.device
        let renderer = try Renderer(device: device)
        let (output, input) = (try device.output(.rgba8, 4, 4), try device.output(.rgba8, 4, 4))
        let library = try await PipelineLibrary.compiled(from: shaders, on: device)
        func submitted(_ buffers: [Pass.Binding: Pass.Argument], reading input: any MTLTexture) async throws {
            let textures: [Pass.Binding: Pass.Argument] = [.texture(0): .texture(output), .texture(1): .texture(input)]
            _ = try await renderer.run([Pass("scaled", bindings: textures.merging(buffers) { $1 }, library: .pipeline(library))])
        }
        await #expect(throws: RenderingError.unmet(.binding(name: "gain", index: 0))) { try await submitted([:], reading: input) }
        await #expect(throws: RenderingError.unmet(.argument(.buffer(5)))) { try await submitted([.buffer(0): .value(Float(2)), .buffer(5): .value(Float(2))], reading: input) }
        await #expect(throws: RenderingError.unmet(.disjointStorage)) { try await submitted([.buffer(0): .value(Float(2))], reading: output) }
    }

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

    @Test func everyDrawOfABatchReadsItsOwnRunOfIndices() async throws {
        let device = try GPU.current.device
        let library = try await PipelineLibrary.compiled(from: shaders, on: device)
        let target = try device.output(.r8, 8, 8)
        let indices = try device.buffer([3, 0, 1, 2, 2, 1, 3] as [UInt16])
        let halves = [1..<4, 4..<7].map { run in Pass.Draw.indexed(.triangle, indexType: .uint16, indexBuffer: indices, indices: run) }
        _ = try await Renderer(device: device).run([.render(into: target) { Pass.RenderCommand.draw(.functions(vertex: "cornered", fragment: "white", library: .pipeline(library)), .batch(halves)) }])
        expectNoDifference(try target.raster(.r8), Raster(width: 8, height: 8) { _, _ in .max })
    }

    @Test func aCancelledProgramSendsNoFurtherCommand() async throws {
        let device = try GPU.current.device
        let renderer = try Renderer(device: device)
        let (steps, step) = AsyncStream<Int>.makeStream()
        let passes = (0..<3).map { number in Pass.encode(label: "step \(number)") { _ throws(RenderingError) in step.yield(number) } }
        try await renderer.offscreen.held(by: #require(device.makeSharedEvent())) {
            let run = Task { try await renderer.run(passes) }
            let first = await steps.first { _ in true }
            run.cancel()
            await #expect(throws: RenderingError.cancelled) { try await run.value }
            #expect(first == 0)
        }
        _ = try await renderer.run(passes)
        step.finish()
        #expect(await Array(steps) == [0, 1, 2])
    }

    // --- [TIMING]

    @Test func aMeasuredProgramStatesATimeForEachOfItsPassesInOrder() async throws {
        let device = try GPU.current.device
        let (flat, brighter) = (try device.output(.rgba16, 2_048, 2_048), try device.output(.rgba16, 2_048, 2_048))
        let library = try await PipelineLibrary.compiled(from: shaders, on: device)
        let passes = [
            Pass("inked", bindings: [.texture(0): .texture(flat), .buffer(0): .value(SIMD2<Float>(1, 0))], library: .pipeline(library)),
            Pass("scaled", bindings: [.texture(0): .texture(brighter), .texture(1): .texture(flat), .buffer(0): .value(Float(2))], library: .pipeline(library))
        ]
        let metrics = try await Renderer.shared(for: device).run(passes, measurePasses: true)
        #expect(metrics.passTimings.map(\.label) == ["inked", "scaled"])
        #expect(metrics.passTimings.compactMap(\.duration).count { $0 > .zero } == 2)
    }

    @Test func aTimeTakenBeforeTheFirstDispatchOfAPassPrecedesItsWorkAndLeavesItItsPipeline() async throws {
        let device = try GPU.current.device
        let side = 2_048
        let output = try device.output(.rgba16, side, side)
        let pipeline = try await PipelineLibrary.compiled(from: shaders, on: device).pipeline(for: ComputeRequest("inked"))
        let heap = try CounterHeapPool(device: device).acquire()
        _ = try await FrameRing(device: device).submit { graph throws(RenderingError) in
            let ink = try graph.scratch.allocate(SIMD2<Float>(1, 0))
            let table = try graph.argumentTable(buffers: [ink.binding], textures: [output])
            try graph.computePass(usages: [PassResourceUsage(resource: output, access: .write(stages: .dispatch))]) { scope in
                scope.setComputePipelineState(pipeline)
                scope.setArgumentTable(table)
                scope.writeTimestamp(counterHeap: heap, index: 0)
                scope.encoder.dispatchThreads(threadsPerGrid: MTLSize(width: side, height: side, depth: 1), threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
                scope.writeTimestamp(counterHeap: heap, index: 1)
            }
        }.completion()
        let entries = try #require(try heap.resolveCounterRange(0..<2))
        let times = entries.withUnsafeBytes { bytes in unsafe bytes.bindMemory(to: MTL4TimestampHeapEntry.self).map(\.timestamp) }
        #expect(times[0] > 0)
        #expect(times[1] > times[0])
        #expect(try output.raster(.rgba16)[side - 1, side - 1] == SIMD4(1, 0, 0, 1))
    }

    @Test func aProgramWithMorePassesThanAHeapHoldsGetsALongerOne() throws {
        let pool = CounterHeapPool(device: try GPU.current.device, configuration: .init(slotsPerHeap: 4, maxLiveHeaps: 1))
        pool.release(try pool.acquire())
        let heap = try pool.acquire(slots: 5)
        #expect(heap.count >= 5)
    }

    @Test func aCounterHeapGivenBackTwiceIsLentOnce() throws {
        let pool = CounterHeapPool(device: try GPU.current.device, configuration: .init(maxLiveHeaps: 1))
        let heap = try pool.acquire()
        pool.release(heap)
        pool.release(heap)
        let again = try pool.acquire()
        #expect(again === heap)
        #expect(throws: RenderingError.unmet(.capacity(2, limit: 1))) { try pool.acquire() }
    }
}
