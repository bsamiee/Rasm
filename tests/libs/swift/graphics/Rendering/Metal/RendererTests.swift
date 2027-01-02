internal import AsyncAlgorithms
internal import Fixtures
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import SchedulingLayout
internal import ShadingLayout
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

    kernel void placed(
        device atomic_uint* counts [[buffer(0)]], constant uint& width [[buffer(1)]], constant packed_uint3& origin [[buffer(\(shading_grid_origin_slot))]], uint3 at [[thread_position_in_grid]]) {
        const uint3 place = at + uint3(origin);
        atomic_fetch_add_explicit(&counts[place.y * width + place.x], 1, memory_order_relaxed);
    }

    kernel void unplaced(device atomic_uint* counts [[buffer(0)]], constant uint& width [[buffer(1)]], uint3 at [[thread_position_in_grid]]) {
        atomic_fetch_add_explicit(&counts[at.y * width + at.x], 1, memory_order_relaxed);
    }

    vertex float4 panel(uint corner [[vertex_id]], constant float& left [[buffer(0)]], constant float& width [[buffer(1)]]) {
        return float4(left + width * (corner % 2), corner < 2 ? -1 : 1, 0, 1);
    }

    fragment float4 tinted(constant float4& ink [[buffer(0)]], constant float& width [[buffer(1)]]) { return ink * width; }
    """

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct RendererTests: Sendable {
    private let renderer: Renderer
    private var device: any MTLDevice { renderer.device }

    init() throws { renderer = try Renderer(device: GPU.current.device) }

    // --- [PASSES]

    @Test func anUnrecognizedCompletionReplacesTheRingBeforeTheNextDraw() async throws {
        let first = renderer.offscreen
        let failure = NSError(domain: MTL4CommandQueueError.errorDomain, code: Int.max)
        let error = try await #require(throws: RenderingError.self) { try await first.execute(at: first.history.revision) { finish in finish(failure) } }
        #expect(first.needsReplacement)
        let id = try #require(first.faultedSubmissionID)
        #expect(error == .submissionFailed(id, failure))
        let target = try device.output(.rgba8, 4, 4)
        let library = try await PipelineLibrary.compiled(from: shaders, on: device)
        _ = try await renderer.run([Pass("inked", bindings: [.texture(0): .texture(target), .buffer(0): .value(SIMD2<Float>(1, 0))], library: .pipeline(library))])
        #expect(renderer.offscreen !== first)
        #expect(!renderer.offscreen.needsReplacement)
        #expect(try target.raster(.rgba8)[0, 0] == SIMD4<UInt8>(255, 0, 0, 255))
    }

    @Test func aBindingTheShaderDeclaresOtherwiseIsRefusedBeforeAnyCommand() async throws {
        let (output, input) = (try device.output(.rgba8, 4, 4), try device.output(.rgba8, 4, 4))
        let library = try await PipelineLibrary.compiled(from: shaders, on: device)
        func submitted(_ buffers: [Pass.Binding: Pass.Argument], reading input: any MTLTexture) async throws {
            let textures = Pass.bindings([output, input])
            _ = try await renderer.run([Pass("scaled", bindings: textures.merging(buffers) { _, buffer in buffer }, library: .pipeline(library))])
        }
        await #expect(throws: RenderingError.unmet(.binding(name: "gain", index: 0))) { try await submitted([:], reading: input) }
        await #expect(throws: RenderingError.unmet(.argument(.buffer(5)))) { try await submitted([.buffer(0): .value(Float(2)), .buffer(5): .value(Float(2))], reading: input) }
        await #expect(throws: RenderingError.unmet(.disjointStorage)) { try await submitted([.buffer(0): .value(Float(2))], reading: output) }
    }

    @Test func aBarrierBehindTheFragmentsOfItsOwnPassIsRefused() async throws {
        let target = try device.output(.rgba8, 16, 16)
        await #expect(throws: RenderingError.unmet(.encoderStages([.vertex, .object, .mesh]))) {
            try await renderer.offscreen.submit { graph throws(RenderingError) in
                try graph.renderPass(descriptor: .color(target, load: .dontCare)) { pass throws(RenderingError) in try pass.barrier(afterEncoderStages: .fragment, beforeEncoderStages: .fragment) }
            }
        }
    }

    @Test func aRequestIsServedByTheFirstLibraryThatHoldsAllOfIt() async throws {
        let own = try await PipelineLibrary.compiled(from: shaders, on: device)
        let served = try ["inked", "rendering_timestamp_primer"].map { name in try renderer.pipelineLibrary(for: ComputeRequest(name), in: .pipeline(own)) }
        #expect(served[0] === own)
        #expect(try served[1] === renderer.pipelineLibrary())
        #expect(throws: RenderingError.functionNotFound(["missing"])) {
            try renderer.pipelineLibrary(for: RenderRequest(.vertex("panel"), fragment: "missing", attachments: [.unspecialized]), in: .pipeline(own))
        }
    }

    @Test func drawsWithStageLocalAndSharedBufferSlots() async throws {
        let library = try await PipelineLibrary.compiled(from: shaders, on: device)
        let output = try device.output(.rgba8, 12, 6)
        let state = RenderState(scissors: [MTLScissorRect(x: 2, y: 1, width: 8, height: 4)])
        func panel(at left: Float, _ ink: SIMD4<Float>) -> Pass.RenderCommand {
            .draw(
                .functions(vertex: "panel", fragment: "tinted", library: .pipeline(library)), .primitives(.triangleStrip, vertexCount: 4), vertexBindings: [.buffer(0): .value(left)],
                fragmentBindings: [.buffer(0): .value(ink)], sharedBindings: [.buffer(1): .value(Float(1))], state: state)
        }
        let draw = Pass.render(into: output) {
            panel(at: -1, SIMD4(1, 0, 0, 1))
            panel(at: 0, SIMD4(0, 1, 0, 1))
        }
        _ = try await renderer.run([draw])
        let drawn = try output.raster(.rgba8)
        #expect([1, 3, 9].map { x in drawn[x, 3] } == [.zero, SIMD4(255, 0, 0, 255), SIMD4(0, 255, 0, 255)])
    }

    // --- [COMMANDS]

    @Test(
        arguments: [([1_204, 301], .all, true), ([301, 1_204], .all, true), ([64, 64], .all, true), (.one, .all, true), ([1_204, 301], [], true), ([1_204, 301], .all, false)]
            as [(SIMD2<UInt32>, scheduling_axis_flags, Bool)]) func aLargeGridNobodyMeasuredIsCutWhereItsKernelReadsItsPartAndDrawsEachPlaceOnce(
            _ grid: SIMD2<UInt32>, _ cut: scheduling_axis_flags, _ isPlaced: Bool
        ) async throws
    {
        let library = try await PipelineLibrary.compiled(from: shaders, on: device)
        let kernel = isPlaced ? "placed" : "unplaced"
        let size = MTLSize(width: Int(grid.x), height: Int(grid.y), depth: 1)
        let dispatch = Pass.Grid.threads(size)
        let count = Int(grid.x * grid.y)
        let counts = try device.buffer([UInt32](repeating: 0, count: count))
        let pass = Pass(kernel, bindings: Pass.bindings(buffers: [.buffer(counts), .value(grid.x)]), library: .pipeline(library), grid: dispatch, cut: cut)
        let metrics = try await renderer.run([pass], measurePasses: true)
        let group = try await dispatch.threadsPerThreadgroup(of: library.pipeline(for: ComputeRequest(kernel)))
        let isCut = isPlaced && (cut.contains(.x) && size.width > group.width || cut.contains(.y) && size.height > group.height)
        #expect((metrics.passTimings.count > 1) == isCut)
        #expect(Set(metrics.passTimings.map(\.label)) == [kernel])
        #expect(try Set(counts.values(UInt32.self, count: count)) == [1])
    }

    @Test func aProgramSendsNothingBehindACancellationOrAFailure() async throws {
        let (steps, step) = AsyncStream<Int>.makeStream()
        func passes(failingAt failed: Int?) -> [Pass] {
            (0..<3).map { number in
                .encode(label: "step \(number)") { _ throws(RenderingError) in
                    step.yield(number)
                    try RenderingError.require(number != failed, .parameters)
                }
            }
        }
        let (whole, failing) = (passes(failingAt: nil), passes(failingAt: 1))
        try await renderer.offscreen.commandQueue.held {
            let run = Task { try await renderer.run(whole) }
            let first = await steps.first { _ in true }
            run.cancel()
            await #expect(throws: RenderingError.cancelled) { try await run.value }
            #expect(first == 0)
        }
        await #expect(throws: RenderingError.unmet(.parameters)) { try await renderer.run(failing) }
        step.finish()
        #expect(await Array(steps) == [0, 1])
    }

    @Test(.timeLimit(.minutes(1))) func aCommandThatMissesAValueIsRecordedAgainWithoutTheOneSentBeforeIt() async throws {
        let (recorded, found) = (Recorded<Int>(), Recorded<Int?>())
        @Sendable func cold() throws(RenderingError) -> Int? {
            try SubmissionWaits.current?.value(for: "cold") { () async throws(RenderingError) in
                _ = try await renderer.offscreen.submit { _ in }.completion()
                return 7
            }
        }
        let passes = (0..<3).map { number in
            Pass.encode(label: "step \(number)") { _ throws(RenderingError) in
                recorded.append(number)
                found.append(try number == 1 ? cold() : nil)
            }
        }
        _ = try await renderer.run(passes)
        #expect(recorded.elements == [0, 1, 1, 2])
        #expect(found.elements == [nil, 7, nil])
    }

    // --- [TENSORS]

    private func extents(_ sides: [Int]) throws -> MTLTensorExtents { try #require(MTLTensorExtents(sides)) }

    @Test func slicesOfOneBufferAreCopiedWhereTheirBytesLieApart() async throws {
        let (width, height) = (8, 4)
        let input = (0..<(width * height)).map(Float.init)
        let numbers = input + [Float](repeating: -1, count: input.count)
        let buffer = try device.buffer(numbers)
        func tensor(at offset: Int) throws -> any MTLTensor {
            let descriptor = MTLTensorDescriptor()
            (descriptor.dataType, descriptor.usage, descriptor.resourceOptions) = (.float32, .compute, buffer.resourceOptions)
            (descriptor.dimensions, descriptor.strides) = (try extents([width, height]), try extents([1, width]))
            return try buffer.makeTensor(descriptor: descriptor, offset: offset)
        }
        func slice(_ tensor: any MTLTensor, at origin: [Int], over extent: [Int]) throws -> TensorSlice { try TensorSlice(tensor, origin: extents(origin), extent: extents(extent)) }
        let (first, second) = (try tensor(at: 0), try tensor(at: input.span.bytes.byteCount))
        let extent = [2, 2]
        let block = try slice(first, at: [2, 1], over: extent)
        #expect(block.bytes == Double(extent.reduce(MemoryLayout<Float>.stride, *)))
        let row = try slice(second, at: [0, 0], over: [width, 1])
        _ = try await renderer.run([.copy(from: block, to: slice(second, at: [0, 0], over: extent)), .copy(from: row, to: slice(second, at: [0, height - 1], over: [width, 1]))])
        let copied: [[Float]] = [[10, 11], [18, 19], [], [10, 11]]
        let expected = copied.flatMap { row in row + Array(repeating: -1, count: width - row.count) }
        #expect(try buffer.values(Float.self, count: numbers.count) == input + expected)
        let (from, to) = (try slice(first, at: [0, 0], over: [2, 1]), try slice(first, at: [1, 0], over: [2, 1]))
        await #expect(throws: RenderingError.unmet(.disjointStorage)) { try await renderer.run([.copy(from: from, to: to)]) }
        #expect(throws: RenderingError.unmet(.region)) { try slice(first, at: [width - 1, 0], over: [2, 1]) }
    }

    @Test func aSliceOfAScalePlaneIsMeasuredInItsOwnBlocks() throws {
        let (scales, planes, descriptor) = (MTLTensorAuxiliaryPlaneDescriptor(), MTLTensorAuxiliaryPlaneDescriptorMap(), MTLTensorDescriptor())
        (scales.dataType, scales.blockFactors) = (.metalFloat8ue8m0, try extents([32, 1]))
        planes.setDescriptor(scales, for: .scales)
        (descriptor.dataType, descriptor.usage, descriptor.dimensions) = (.int8, .compute, try extents([64, 8]))
        let plain = try device.makeTensor(descriptor: descriptor)
        descriptor.auxiliaryPlanes = planes
        let scaled = try device.makeTensor(descriptor: descriptor)
        func bytes(of tensor: any MTLTensor, _ plane: MTLTensorPlaneType, over extent: [Int]) throws -> Double {
            try TensorSlice(tensor, origin: extents([0, 0]), extent: extents(extent), plane: plane).bytes
        }
        #expect(try [bytes(of: scaled, .data, over: [64, 8]), bytes(of: scaled, .scales, over: [2, 8])] == [512, 16])
        #expect(throws: RenderingError.unmet(.region)) { try bytes(of: scaled, .scales, over: [3, 8]) }
        #expect(throws: RenderingError.unmet(.parameters)) { try bytes(of: plain, .scales, over: [2, 8]) }
    }

    // --- [TIMING]

    @Test func aTimeTakenBeforeTheFirstDispatchOfAPassPrecedesItsWorkAndLeavesItItsPipeline() async throws {
        let side = 2_048
        let output = try device.output(.rgba16, side, side)
        let pipeline = try await PipelineLibrary.compiled(from: shaders, on: device).pipeline(for: ComputeRequest("inked"))
        let heap = try CounterHeapPool(device: device).acquire()
        _ = try await renderer.offscreen.submit { graph throws(RenderingError) in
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
        let times = unsafe entries.withUnsafeBytes { bytes in unsafe bytes.bindMemory(to: MTL4TimestampHeapEntry.self).map(\.timestamp) }
        #expect(times[0] > 0)
        #expect(times[1] > times[0])
        #expect(try output.raster(.rgba16)[side - 1, side - 1] == SIMD4(1, 0, 0, 1))
    }

    @Test static func aCounterHeapGivenBackTwiceIsLentOnce() throws {
        let pool = try CounterHeapPool(device: GPU.current.device, configuration: .init(maxLiveHeaps: 1))
        let heap = try pool.acquire()
        pool.release(heap)
        pool.release(heap)
        let again = try pool.acquire()
        #expect(again === heap)
        #expect(throws: RenderingError.unmet(.capacity(2, limit: 1))) { try pool.acquire() }
    }
}
