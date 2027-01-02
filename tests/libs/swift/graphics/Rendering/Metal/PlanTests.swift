internal import Concurrency
internal import Darwin
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import SchedulingLayout
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private let shaders = """
    #include <metal_stdlib>

    kernel void begun(constant uint& digit [[buffer(0)]], device uint& number [[buffer(1)]]) { number = digit; }
    kernel void incremented(device uint& digit [[buffer(0)]]) { digit += 1; }
    kernel void appended(constant uint& digit [[buffer(0)]], device uint& number [[buffer(1)]], constant uint& before [[buffer(2)]]) { number = before * 10 + digit; }
    kernel void filled(metal::texture3d<float, metal::access::write> volume [[texture(0)]], uint3 at [[thread_position_in_grid]]) { volume.write(float4(1), at); }
    kernel void painted(metal::texture2d<float, metal::access::write> picture [[texture(0)]], uint2 at [[thread_position_in_grid]]) { picture.write(1, at); }
    """

private enum Role: UInt32 {
    case digit
    case number
}

extension scheduling_resource {
    @unsafe fileprivate init(_ kind: scheduling_resource_kind, _ source: scheduling_source, _ role: Role, format: scheduling_format = .any, side: UInt32 = 0, identity: UInt64 = 1) {
        unsafe self.init()
        unsafe (self.kind, self.source, self.role, self.format, self.identity) = (kind, source, role.rawValue, format, identity)
        unsafe (extent, bytes) = kind == .buffer ? ((0, 0, 0), UInt64(MemoryLayout<UInt32>.stride)) : ((side, side, 1), 0)
    }
}

extension scheduling_plan {
    private static let room = 1_024

    @unsafe fileprivate static func write(
        _ function: StaticString, over side: UInt32 = 1, binding bound: [(scheduling_resource, scheduling_access)], counted: UInt32 = 0, offset: UInt64 = 0, regions: [scheduling_region] = [],
        at storage: UnsafeMutableRawPointer?
    ) -> Int {
        let arguments = unsafe bound.enumerated().map { index, binding in
            let (resource, access) = unsafe binding
            var argument = unsafe scheduling_argument()
            unsafe (argument.kind, argument.slot, argument.resource, argument.access) = (resource.kind == .buffer ? .buffer : .texture, UInt32(index), UInt32(index + 1), access)
            return unsafe argument
        }
        return unsafe storage.map { storage in
            var free = unsafe storage + MemoryLayout<Self>.stride
            func list<Element>(_ elements: [Element]) -> UnsafePointer<Element> {
                let first = unsafe free.alignedUp(for: Element.self).bindMemory(to: Element.self, capacity: elements.count)
                unsafe first.initialize(from: elements, count: elements.count)
                unsafe free = UnsafeMutableRawPointer(first + elements.count)
                return unsafe UnsafePointer(first)
            }
            let pass = unsafe scheduling_pass(
                function: UnsafeRawPointer(function.utf8Start).assumingMemoryBound(to: CChar.self), linked: nil, linked_count: 0, chain: nil, constants: nil, constant_count: 0,
                arguments: list(arguments), argument_count: arguments.count, draw: nil, grid: (side, side, 1), origin: (0, 0, 0), unit: .threads, group: (0, 0, 0), cut: [], counted: counted,
                counted_offset: offset, weight: 0, block: 0)
            var resources = unsafe bound.map(\.0)
            unsafe (resources[0].regions, resources[0].region_count) = (regions.isEmpty ? nil : list(regions), regions.count)
            var plan = unsafe Self()
            unsafe (plan.resources, plan.resource_count, plan.passes, plan.pass_count) = (list(resources), bound.count, list([pass]), 1)
            unsafe storage.storeBytes(of: plan, as: Self.self)
            return unsafe free - storage
        } ?? room
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct PlanTests: Sendable {
    private let stream = Pass.Plan.Stream()
    private let kernels: PipelineLibrary

    init() async throws { kernels = try await PipelineLibrary.compiled(from: shaders, on: GPU.current.device) }

    // --- [STREAMS]

    @Test func theStatesOfAStreamAreReadInTheGraphThatTakesItsSteps() async throws {
        let output = try kernels.device.buffer([UInt32(0), 0])
        let steps = [UInt32(1), 2, 3].enumerated().map { step, digit in appending(digit, at: step) }
        _ = try await FrameRing.alone(on: kernels.device).submit { graph throws(RenderingError) in
            try steps.encodeEach { step throws(RenderingError) in try graph.encode(step) }
            let (before, current) = stream.recorded(in: graph).states(of: Role.number, at: steps.count - 1)
            let stride = MemoryLayout<UInt32>.stride
            let buffers = [before?.buffer, current?.buffer].compactMap(\.self)
            try RenderingError.require(buffers.count == 2, .requiredInput)
            try zip(0..., buffers).encodeEach { place, buffer throws(RenderingError) in try graph.encode(.copy(from: buffer, to: output, size: stride, targetOffset: stride * place)) }
        }.completion()
        #expect(try output.values(UInt32.self, count: 2) == [12, 123])
    }

    @Test func awaitedPlansThatOverlapOnAStreamFollowOneAnother() async throws {
        let (renderer, executor) = (try Renderer(device: kernels.device), ManualExecutor())
        @Sendable func pass(_ digit: UInt32) -> Pass { .awaiting { _, _ in [.plan(appending(digit))] } }
        _ = try await renderer.run([pass(1)])
        _ = try await renderer.run([pass(2)])
        let sent = try await renderer.offscreen.turn.withLock { () async throws(RenderingError) in
            let sent = ([3, 4] as [UInt32]).map { digit in Task(executorPreference: executor) { try await renderer.run([pass(digit)]) } }
            executor.runUntilIdle()
            return sent
        }
        executor.release()
        _ = try await (sent[0].value, sent[1].value)
        #expect(try number == 1_234)
    }

    @Test(.timeLimit(.minutes(1))) func aPassMayAwaitWorkOnTheRingItsProgramRunsOn() async throws {
        let renderer = try Renderer(device: kernels.device)
        let awaited = Pass.awaiting { _, ring async throws(RenderingError) in
            _ = try await ring.submit { _ in }.completion()
            return [.plan(appending(2))]
        }
        _ = try await renderer.run([.plan(appending(1)), awaited])
        #expect(try number == 12)
    }

    @Test func aPairWhoseIdentityChangesStartsAgain() async throws {
        let renderer = try Renderer(device: kernels.device)
        _ = try await renderer.run([.plan(appending(1)), .plan(appending(2)), .plan(appending(3, identity: 2)), .plan(appending(4, identity: 2))])
        #expect(try number == 34)
    }

    @Test func aStreamEmptiedWhileAFrameIsRecordedRefusesThatFrame() async throws {
        let ring = try FrameRing.alone(on: kernels.device)
        await #expect(throws: RenderingError.cancelled) {
            try await ring.submit { graph throws(RenderingError) in
                try graph.encode(appending(1))
                stream.removeAll()
            }
        }
        #expect(try number == nil)
        _ = try await ring.submit { graph throws(RenderingError) in try graph.encode(appending(2)) }.completion()
        #expect(try number == 2)
    }

    @Test func aPreparedResultIsReplacedOnceItsFrameFinishesAndTheOneBeforeItMayLookItUpAsItGoes() throws {
        let (history, freed) = (FrameHistory(device: kernels.device), Recorded<[Int?]>())
        let keys = [UInt64(0), 1].map { shape in PreparedResources.Key(bundles: [], pipelines: ObjectIdentifier(kernels), shape: shape, outputs: [], inputs: []) }
        @Sendable func held() -> [Int?] { keys.map { key in history.prepared.value(for: key)?.resources[0]?.buffer?.length } }
        func committed(_ first: any MTLBuffer, _ second: any MTLBuffer) -> PlanChanges {
            var changes = PlanChanges(revision: history.revision)
            changes.prepared = Dictionary(
                uniqueKeysWithValues: zip(keys, [first, second]).map { key, buffer in (key, PreparedResources.Outputs([0: .buffer(buffer)], for: key, in: appending(1), library: .pipeline(kernels))) })
            changes.commit(in: history, isFinal: true)
            return changes
        }
        func watched() throws -> any MTLBuffer {
            let page = Int(getpagesize())
            let bytes = UnsafeMutableRawPointer.allocate(byteCount: page, alignment: page)
            let buffer = unsafe kernels.device.makeBuffer(bytesNoCopy: bytes, length: page, options: .storageModeShared) { bytes, _ in
                unsafe bytes.deallocate()
                freed.append(held())
            }
            return try #require(buffer)
        }
        let (short, long) = (try kernels.device.buffer([UInt32(0)]), try kernels.device.buffer([UInt64(0)]))
        try committed(watched(), short).finish(in: history)
        let second = committed(long, long)
        #expect(held() == [8, 8])
        #expect(freed.elements == [])
        second.finish(in: history)
        #expect(freed.elements == [[8, 8]])
        let third = committed(short, long)
        #expect(held() == [4, 8])
        third.fail(in: history)
        #expect(held() == [8, 8])

        let late = committed(short, short)
        history.removeAll()
        history.prepared.removeAll()
        let last = committed(long, short)
        late.finish(in: history)
        #expect(held() == [8, 4])
        let other = FrameHistory(device: kernels.device)
        #expect(keys.allSatisfy { key in other.prepared.value(for: key) == nil })
        last.finish(in: history)
        #expect(keys.map { key in other.prepared.value(for: key)?.resources[0]?.buffer?.length } == [8, 4])

        let pair = PreparedResources.Outputs([0: .buffer(short), 1: .buffer(long)], for: keys[0], in: appending(1), library: .pipeline(kernels))
        var cache = PreparedResources.cache(limit: pair.bytes - 1)
        cache.insert(pair, forKey: keys[0])
        #expect(cache.peek(keys[0]) == nil)
        #expect(cache.totalCost == 0)
    }

    private var number: UInt32? { get throws(AllocationError) { try stream.submitted.states(of: Role.number).current?.buffer?.values(UInt32.self, count: 1).first } }

    private func appending(_ digit: UInt32, at step: Int? = nil, identity: UInt64 = 1) -> Pass.Plan {
        Pass.Plan(reading: [Role.digit: .array([digit])], stream: stream, step: step, library: .pipeline(kernels)) { request, storage, _, _ in
            let isKept = unsafe request.pointee.kept & 1 == 1
            let begun = unsafe [(scheduling_resource(.buffer, .caller, .digit), scheduling_access.read), (scheduling_resource(.buffer, .next, .number, identity: identity), .written)]
            return unsafe scheduling_plan.write(
                isKept ? "appended" : "begun", binding: begun + (isKept ? [(scheduling_resource(.buffer, .previous, .number, identity: identity), .read)] : []), at: storage)
        }
    }

    // --- [VOLUMES]

    @Test func aSparseVolumeMapsOnlyOnSubmissionAndKeepsItsOwnRegions() async throws {
        let ring = try FrameRing.alone(on: kernels.device)
        @Sendable func volume(_ extent: UInt32) -> Pass.Plan {
            Pass.Plan(reading: [Role: Pass.Plan.Resource?](), stream: stream, library: .pipeline(kernels)) { _, storage, _, _ in
                var resource = unsafe scheduling_resource(.volume, .next, .number, format: .rgba8_unorm, side: 64)
                unsafe resource.extent.2 = 64
                let box = scheduling_region(origin: (0, 0, 0), extent: (extent, extent, extent))
                return unsafe scheduling_plan.write("filled", binding: [(resource, .written)], regions: [box], at: storage)
            }
        }
        let abandoned = Recorded<any MTLTexture>()
        await #expect(throws: RenderingError.cancelled) {
            try await ring.submit { graph throws(RenderingError) in
                try graph.encode(volume(1))
                let texture = try RenderingError.require(stream.recorded(in: graph).states(of: Role.number).current?.texture, or: .unavailable(.plan))
                abandoned.append(texture)
                throw .cancelled
            }
        }
        let unused = try #require(abandoned.elements.first)
        #expect(VolumePages.of(unused)?.needsMapping == true)
        func mapped(_ extent: UInt32) async throws -> any MTLTexture {
            _ = try await volume(extent).run(label: "Volume", on: ring)
            let texture = try #require(stream.submitted.states(of: Role.number).current?.texture)
            #expect(VolumePages.of(texture)?.needsMapping == false)
            return texture
        }
        let first = try await mapped(1)
        let second = try await mapped(1)
        let changed = try await mapped(64)
        #expect(first !== second)
        #expect(first !== changed)
        let small = try #require(VolumePages.of(first))
        let large = try #require(VolumePages.of(changed))
        #expect(large.heap.size > small.heap.size)
        let invalid = try await #require(throws: RenderingError.self) { try await mapped(65) }
        #expect(invalid.refusal?.place == "resources[0].regions[0]")
    }

    // --- [DESTINATIONS]

    @Test func indirectArgumentsAndCopiesMustFitTheDeclaredBufferRegion() async throws {
        let arguments = MTLDispatchThreadsIndirectArguments(threadsPerGrid: (1, 1, 1), threadsPerThreadgroup: (1, 1, 1))
        let large = try kernels.device.buffer(copying: arguments)
        let output = try kernels.device.buffer(of: SIMD4<UInt32>.self, count: 1)
        let indirect = Pass.Plan(reading: [Role.digit: .buffer(large, length: 4)], writing: [Role.number: .buffer(output, length: 4)], library: .pipeline(kernels)) { _, storage, _, _ in
            unsafe scheduling_plan.write(
                "begun", binding: [(scheduling_resource(.buffer, .caller, .digit), .read), (scheduling_resource(.buffer, .caller, .number), .written)], counted: 1, offset: 4, at: storage)
        }
        let update = Pass.Plan(reading: [Role.digit: .buffer(large, length: 3)], writing: [Role.digit: .buffer(output, length: 4)], library: .pipeline(kernels)) { _, storage, _, _ in
            unsafe scheduling_plan.write("incremented", binding: [(scheduling_resource(.buffer, .caller, .digit), .updated)], at: storage)
        }
        await #expect(throws: RenderingError.unmet(.region)) { try await indirect.run(label: "Indirect", on: .alone(on: kernels.device)) }
        await #expect(throws: RenderingError.unmet(.matchingExtent)) { try await update.run(label: "Update", on: .alone(on: kernels.device)) }
    }

    @Test func aPictureNobodySuppliedIsMadeInTheFormatItsCallerNames() async throws {
        let results = try await painting(.destination(format: .rgba16Float)).run(label: "Painted", on: .alone(on: kernels.device))
        let picture = try #require(results[Role.number]?.texture)
        #expect(picture.pixelFormat == .rgba16Float)
        #expect(SIMD2(picture.width, picture.height) == SIMD2(4, 4))
    }

    @Test(arguments: [(.invalid, .plane, .any), (.rgba16Float, .plane, .rgba8_unorm), (.rgba16Float, .buffer, .any)] as [(MTLPixelFormat, scheduling_resource_kind, scheduling_format)])
    func aFormatThePlanCannotWriteIsRefused(format: MTLPixelFormat, kind: scheduling_resource_kind, stated: scheduling_format) async throws {
        let ring = try FrameRing.alone(on: kernels.device)
        await #expect(throws: RenderingError.unmet(.pixelFormat(format))) { try await painting(.destination(format: format), as: kind, in: stated).run(label: "Painted", on: ring) }
    }

    private func painting(_ picture: Pass.Plan.Resource, as kind: scheduling_resource_kind = .plane, in format: scheduling_format = .any) -> Pass.Plan {
        Pass.Plan(size: SIMD2(4, 4), writing: [Role.number: picture], library: .pipeline(kernels)) { _, storage, _, _ in
            unsafe scheduling_plan.write("painted", over: 4, binding: [(scheduling_resource(kind, .caller, .number, format: format, side: 4), .written)], at: storage)
        }
    }

    // --- [RESULTS]

    @Test(
        arguments: [
            (8, 12, nil, .success([11, 23, 47])), (8, nil, nil, .success([11, 23, 47, 99])), (8, 12, 1..<3, .success([23, 47])), (8, 12, 2..<2, .success([])), (8, 10, 0..<2, .success([11, 23])),
            (8, 12, 1..<4, .failure(.unmet(.region))), (8, 10, nil, .failure(.unmet(.region))), (-4, 8, nil, .failure(.unmet(.region))), (.max, 8, nil, .failure(.unmet(.region)))
        ] as [(Int, Int?, Range<Int>?, Result<[UInt32], RenderingError>)]) func theRowsOfAResultAreTheWholeOnesInsideItsPlace(
            offset: Int, length: Int?, rows: Range<Int>?, expected: Result<[UInt32], RenderingError>
        ) throws
    {
        let results = Pass.Plan.Results(resources: [Role.number.rawValue: .buffer(try kernels.device.buffer([UInt32(98), 98, 11, 23, 47, 99]), offset: offset, length: length)])
        let copied = Result { () throws(RenderingError) in try unsafe results.rows(of: UInt32.self, for: Role.number, in: rows) }
        let borrowed = Result { () throws(RenderingError) in try unsafe results.withRows(of: UInt32.self, for: Role.number, in: rows) { words in words.indices.map { index in words[index] } } }
        #expect(copied == expected)
        #expect(borrowed == expected)
    }

    @Test func unalignedRowsCanBeCopiedButCannotBeBorrowed() throws {
        let buffer = try kernels.device.buffer([UInt8(0), 7, 7, 11, 11])
        let copied = try unsafe buffer.rows(of: UInt16.self, offset: 1)
        #expect(copied == [0x0707, 0x0B0B])
        #expect(throws: RenderingError.unmet(.region)) { try unsafe buffer.withRows(of: UInt16.self, offset: 1) { $0.count } }
        let empty = try unsafe buffer.withRows(of: UInt16.self, offset: 1, count: 0) { $0.count }
        #expect(empty == 0)
    }

    @Test func aResultNobodyWroteOrCanReadIsRefused() throws {
        let results = Pass.Plan.Results(resources: [Role.number.rawValue: .buffer(try kernels.device.buffer(of: UInt32.self, count: 1, options: .storageModePrivate))])
        #expect(throws: RenderingError.unmet(.storageMode(.shared))) { try unsafe results.rows(of: UInt32.self, for: Role.number) }
        #expect(throws: RenderingError.unavailable(.plan)) { try unsafe results.rows(of: UInt32.self, for: Role.digit) }
        #expect(throws: RenderingError.unmet(.storageMode(.shared))) { try unsafe results.withRows(of: UInt32.self, for: Role.number) { $0.count } }
        #expect(throws: RenderingError.unavailable(.plan)) { try unsafe results.withRows(of: UInt32.self, for: Role.digit) { $0.count } }
    }
}
