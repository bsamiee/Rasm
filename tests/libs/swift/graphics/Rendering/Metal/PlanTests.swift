internal import Fixtures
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

    kernel void begun(constant uint& next [[buffer(0)]], device uint& number [[buffer(1)]]) { number = next; }

    kernel void appended(constant uint& before [[buffer(0)]], constant uint& next [[buffer(1)]], device uint& number [[buffer(2)]]) { number = before * 10 + next; }

    kernel void raised(device uint& number [[buffer(0)]], constant uint& next [[buffer(1)]]) { number = number * 10 + next; }

    kernel void sized(constant uint& groups [[buffer(0)]], device packed_uint3* arguments [[buffer(1)]]) {
        arguments[0] = packed_uint3(0);
        arguments[1] = packed_uint3(groups, 1, 1);
    }

    kernel void placed(
        device atomic_uint* counts [[buffer(0)]], constant uint& width [[buffer(1)]], constant packed_uint3& origin [[buffer(\(grid_origin_slot))]], uint3 at [[thread_position_in_grid]]) {
        const uint3 place = at + uint3(origin);
        atomic_fetch_add_explicit(&counts[place.y * width + place.x], 1, memory_order_relaxed);
    }

    kernel void unplaced(device atomic_uint* counts [[buffer(0)]], constant uint& width [[buffer(1)]], uint3 at [[thread_position_in_grid]]) {
        atomic_fetch_add_explicit(&counts[at.y * width + at.x], 1, memory_order_relaxed);
    }

    kernel void tallied(device atomic_uint& count [[buffer(0)]]) { atomic_fetch_add_explicit(&count, 1, memory_order_relaxed); }

    kernel void filled(texture2d<float, access::write> picture [[texture(0)]], constant float& light [[buffer(1)]], uint2 at [[thread_position_in_grid]]) { picture.write(float4(light), at); }

    struct Named {
        float gain;
        texture2d<float> picture;
    };

    kernel void taken(constant Named& named [[buffer(0)]], device float& light [[buffer(1)]]) { light = named.gain * named.picture.read(uint2(0)).x; }

    struct Layer {
        float depth;
        float light;
    };

    struct Placed {
        float4 position [[position]];
        float light [[flat]];
    };

    vertex Placed layered(constant Layer* layers [[buffer(0)]], uint corner [[vertex_id]], uint layer [[instance_id]]) {
        return {float4(corner == 1 ? 3 : -1, corner == 2 ? 3 : -1, layers[layer].depth, 1), layers[layer].light};
    }

    fragment float4 inked(Placed placed [[stage_in]]) { return float4(placed.light); }

    fragment float4 doubled(Placed placed [[stage_in]], texture2d<float> under [[texture(0)]]) { return under.read(uint2(placed.position.xy)) * 2; }
    """

private struct Program: Sendable {
    enum Content: Sendable {
        case words(Int)
        case plane(scheduling_format, side: UInt32, levels: UInt32 = 1)
    }

    enum Argument: Sendable {
        case words(Int, scheduling_access = .read, offset: UInt64 = 0)
        case plane(Int, scheduling_access = .read, level: UInt32 = 0)
        case record([UInt64], naming: Int, level: UInt32, at: UInt64)
    }

    struct Resource: Sendable {
        let source: scheduling_source
        let content: Content
        var role = PlanTests.Role.seed
        var identity: UInt64 = 0
        var isZeroed = false
        var making: [Program] = []
    }

    struct Draw: Sendable {
        let layer: UInt32
        let target: scheduling_target
        var depth: scheduling_target?
    }

    struct Step: Sendable {
        let function: StaticString
        var arguments: [Argument] = []
        var grid: SIMD2<UInt32> = [1, 1]
        var cut: scheduling_axis_flags = []
        var counted: (place: Int, offset: UInt64)?
        var draw: Draw?
    }

    let resources: [Resource]
    let steps: [Step]
}

// --- [STATEMENT]

@safe private struct Sheet {
    private var free: UnsafeMutableRawPointer

    init(after start: UnsafeMutableRawPointer) { unsafe free = start + MemoryLayout<scheduling_plan>.stride }

    static func name(_ text: StaticString) -> UnsafePointer<CChar> { unsafe UnsafeRawPointer(text.utf8Start).assumingMemoryBound(to: CChar.self) }

    mutating func list<Element>(_ elements: [Element]) -> UnsafePointer<Element> {
        let first = unsafe free.alignedUp(for: Element.self).bindMemory(to: Element.self, capacity: elements.count)
        unsafe first.initialize(from: elements, count: elements.count)
        unsafe free = UnsafeMutableRawPointer(first + elements.count)
        return unsafe UnsafePointer(first)
    }

    func length(from start: UnsafeMutableRawPointer) -> Int { unsafe free - start }
}

extension Program {
    fileprivate func write(at storage: UnsafeMutableRawPointer) -> Int {
        var sheet = unsafe Sheet(after: storage)
        let plan = unsafe stated(on: &sheet)
        unsafe storage.storeBytes(of: plan, as: scheduling_plan.self)
        return unsafe sheet.length(from: storage)
    }

    fileprivate func stated(on sheet: inout Sheet) -> scheduling_plan {
        let held = unsafe resources.map { resource in unsafe resource.stated(on: &sheet) }
        let passes = unsafe steps.map { step in unsafe step.stated(on: &sheet) }
        return unsafe scheduling_plan(resources: sheet.list(held), resource_count: held.count, passes: sheet.list(passes), pass_count: passes.count, shape: 0, reach: (0, 0), step: 0, reserved: 0)
    }
}

extension Program.Resource {
    fileprivate func stated(on sheet: inout Sheet) -> scheduling_resource {
        let made = unsafe making.first.map { program in unsafe sheet.list([program.stated(on: &sheet)]) }
        let (kind, format, side, levels, bytes): (scheduling_resource_kind, scheduling_format, UInt32, UInt32, UInt64) =
            switch content {
            case .words(let count): (.buffer, scheduling_format_any, 0, 0, UInt64(4 * count))
            case .plane(let format, let side, let levels): (.plane, format, side, levels, 0)
            }
        return unsafe scheduling_resource(
            kind: kind, source: source, format: format, role: role.rawValue, extent: (side, side, 0), levels: levels, bytes: bytes, identity: identity, made: made, zeroed: isZeroed ? 1 : 0, pair: 0,
            step: 0, reserved: 0)
    }
}

extension Program.Argument {
    fileprivate func stated(at slot: Int, for stage: scheduling_stage, on sheet: inout Sheet) -> [scheduling_argument] {
        func argument(
            _ kind: scheduling_argument_kind, _ place: Int? = nil, _ access: scheduling_access = .read, level: UInt32 = 0, offset: UInt64 = 0, size: Int = 0, bytes: UnsafeRawPointer? = nil
        ) -> scheduling_argument {
            unsafe scheduling_argument(
                kind: kind, slot: UInt32(slot), resource: place.map { place in UInt32(place + 1) } ?? 0, access: access, level: level, plane: 0, stage: stage, reach: (0, 0), offset: offset,
                size: UInt64(size), bytes: bytes)
        }
        return switch self {
        case .words(let place, let access, let offset): unsafe [argument(.buffer, place, access, offset: offset)]
        case .plane(let place, let access, let level): unsafe [argument(.texture, place, access, level: level)]
        case .record(let words, let place, let level, let offset):
            unsafe [argument(.record, size: 8 * words.count, bytes: UnsafeRawPointer(sheet.list(words))), argument(.handle, place, level: level, offset: offset)]
        }
    }
}

extension Program.Draw {
    fileprivate func stated(on sheet: inout Sheet) -> scheduling_draw {
        let depth = unsafe self.depth.map { depth in unsafe sheet.list([depth]) }
        return unsafe scheduling_draw(vertex: Sheet.name("layered"), object: nil, targets: sheet.list([target]), target_count: 1, depth: depth, primitive: .triangle, comparison: .less)
    }
}

extension Program.Step {
    fileprivate func stated(on sheet: inout Sheet) -> scheduling_pass {
        let inputs = unsafe draw == nil ? [] : Program.Argument.words(0).stated(at: 0, for: .vertex, on: &sheet)
        let bound = unsafe arguments.enumerated().flatMap { slot, argument in unsafe argument.stated(at: slot, for: .main, on: &sheet) } + inputs
        let drawn = unsafe draw.map { draw in unsafe sheet.list([draw.stated(on: &sheet)]) }
        return unsafe scheduling_pass(
            function: Sheet.name(function), linked: nil, linked_count: 0, chain: nil, constants: nil, constant_count: 0, arguments: sheet.list(bound), argument_count: bound.count, draw: drawn,
            grid: draw == nil ? (grid.x, grid.y, 1) : (3, 1, 1), origin: (0, draw?.layer ?? 0, 0), unit: counted == nil ? .threads : .groups, group: counted == nil ? (0, 0, 0) : (1, 1, 1), cut: cut,
            counted: counted.map { counted in UInt32(counted.place + 1) } ?? 0, counted_offset: counted?.offset ?? 0, weight: 0, block: 0)
    }
}

extension scheduling_target {
    fileprivate static func onto(_ place: Int, _ access: scheduling_access, clear: Float = 0, blend: scheduling_blend = .added) -> Self {
        Self(resource: UInt32(place + 1), level: 0, plane: 0, reserved: 0, access: access, blend: blend, clear: packed_float4(x: clear, y: clear, z: clear, w: clear))
    }
}

extension Pass.Plan {
    fileprivate init(
        room: Int = 0, reading: [PlanTests.Role: Resource?] = [:], writing: [PlanTests.Role: Resource] = [:], making: Set<PlanTests.Role> = [], stream: Stream? = nil, step: Int? = nil,
        library: Pass.Library, _ program: @escaping @Sendable (_ isKept: Bool) -> Program
    ) {
        self.init(reading: reading, writing: writing, making: making, stream: stream, step: step, library: library) { request, storage, size, _ in
            switch size < room {
            case true: room
            case false: unsafe storage.map { storage in unsafe program(request.pointee.kept & 1 == 1).write(at: storage) } ?? 0
            }
        }
    }

    fileprivate static func appending(_ digit: UInt32, on stream: Stream, at step: Int? = nil, as identity: UInt64 = 1, from library: Pass.Library) -> Self {
        Self(reading: [.seed: .array([digit])], stream: stream, step: step, library: library) { isKept in
            let digits = Program.Resource(source: .caller, content: .words(1))
            let (next, previous) = (scheduling_source.next, scheduling_source.previous)
            let states = (isKept ? [next, previous] : [next]).map { source in Program.Resource(source: source, content: .words(1), role: .digits, identity: identity) }
            let step =
                isKept ? Program.Step(function: "appended", arguments: [.words(2), .words(0), .words(1, .written)]) : Program.Step(function: "begun", arguments: [.words(0), .words(1, .written)])
            return Program(resources: [digits] + states, steps: [step])
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct PlanTests {
    enum Role: UInt32 {
        case seed
        case table
        case digits
        case shown
    }

    private func kernels() async throws -> (device: any MTLDevice, library: Pass.Library) {
        let device = try GPU.current.device
        return (device, .pipeline(try await PipelineLibrary.compiled(from: shaders, on: device)))
    }

    private func number(on stream: Pass.Plan.Stream) throws -> UInt32? { try stream.states(of: Role.digits).current?.buffer?.values(UInt32.self, count: 1).first }

    // --- [MEMORY]

    @Test(arguments: [0, 1 << 16]) func scratchKeepsWhatALaterPassReadsAndStartsAtZeroWhereAsked(room: Int) async throws {
        let (device, library) = try await kernels()
        let output = try device.buffer([UInt32.max])
        let plan = Pass.Plan(room: room, reading: [.seed: .array([1, 2, 3] as [UInt32])], writing: [.digits: .buffer(output)], library: library) { _ in
            Program(
                resources: [
                    .init(source: .caller, content: .words(3)), .init(source: .scratch, content: .words(1)), .init(source: .scratch, content: .words(1)),
                    .init(source: .scratch, content: .words(1), isZeroed: true), .init(source: .caller, content: .words(1), role: .digits)
                ],
                steps: [
                    .init(function: "begun", arguments: [.words(0), .words(1, .written)]), .init(function: "appended", arguments: [.words(1), .words(0, offset: 4), .words(2, .written)]),
                    .init(function: "raised", arguments: [.words(3, .updated), .words(0, offset: 8)]), .init(function: "appended", arguments: [.words(2), .words(3), .words(4, .written)])
                ])
        }
        _ = try await Renderer(device: device).run([.plan(plan)])
        #expect(try output.values(UInt32.self, count: 1) == [123])
    }

    @Test func aPreparedResourceIsMadeOnceForEachVersionOfWhatItIsMadeFrom() async throws {
        let (device, library) = try await kernels()
        let renderer = try Renderer(device: device)
        let (seed, output) = (try device.buffer([UInt32(0)]), try device.buffer([UInt32(0)]))
        func made(from digit: UInt32, version: UInt64?) async throws -> UInt32 {
            unsafe seed.contents().storeBytes(of: digit, as: UInt32.self)
            let plan = Pass.Plan(reading: [.seed: .buffer(seed, version: version)], writing: [.digits: .buffer(output)], library: library) { _ in
                let twice = Program(
                    resources: [.init(source: .caller, content: .words(1)), .init(source: .caller, content: .words(1), role: .table)],
                    steps: [.init(function: "appended", arguments: [.words(0), .words(0), .words(1, .written)])])
                return Program(
                    resources: [.init(source: .prepared, content: .words(1), role: .table, identity: 0x5EED, making: [twice]), .init(source: .caller, content: .words(1), role: .digits)],
                    steps: [.init(function: "begun", arguments: [.words(0), .words(1, .written)])])
            }
            _ = try await renderer.run([.plan(plan)])
            return try output.values(UInt32.self, count: 1)[0]
        }
        let numbers = try await [made(from: 3, version: 1), made(from: 5, version: 1), made(from: 5, version: 2), made(from: 7, version: nil), made(from: 9, version: 1)]
        #expect(numbers == [33, 33, 55, 77, 33])
    }

    // --- [PASSES]

    @Test func aPassRunsAsManyGroupsAsTheOneBeforeItCounted() async throws {
        let (device, library) = try await kernels()
        let output = try device.buffer([UInt32.max])
        let plan = Pass.Plan(reading: [.seed: .array([UInt32(3)])], writing: [.digits: .buffer(output)], library: library) { _ in
            Program(
                resources: [.init(source: .caller, content: .words(1)), .init(source: .scratch, content: .words(6)), .init(source: .caller, content: .words(1), role: .digits, isZeroed: true)],
                steps: [.init(function: "sized", arguments: [.words(0), .words(1, .written)]), .init(function: "tallied", arguments: [.words(2, .updated)], counted: (place: 1, offset: 12))])
        }
        _ = try await Renderer(device: device).run([.plan(plan)])
        #expect(try output.values(UInt32.self, count: 1) == [3])
    }

    @Test(
        arguments: [
            ("placed", [1_204, 301], .all, true), ("placed", [301, 1_204], .all, true), ("placed", [1_204, 301], .y, true), ("placed", [64, 64], .all, false), ("placed", [1_204, 301], [], false),
            ("unplaced", [1_204, 301], .all, false)
        ] as [(StaticString, SIMD2<UInt32>, scheduling_axis_flags, Bool)], [false, true]) func aLargeGridNobodyMeasuredIsCutWhereItsKernelReadsItsPartAndDrawsEachPlaceOnce(
            _ kernel: (function: StaticString, grid: SIMD2<UInt32>, cut: scheduling_axis_flags, isCut: Bool), isPlanned: Bool
        ) async throws
    {
        let (device, library) = try await kernels()
        let (function, grid, cut, isCut) = kernel
        let count = Int(grid.x * grid.y)
        let output = try device.buffer([UInt32](repeating: 0, count: count))
        let plan = Pass.Plan(reading: [.seed: .array([grid.x])], writing: [.digits: .buffer(output)], library: library) { _ in
            Program(
                resources: [.init(source: .caller, content: .words(1)), .init(source: .caller, content: .words(count), role: .digits)],
                steps: [.init(function: function, arguments: [.words(1, .updated), .words(0)], grid: grid, cut: cut)])
        }
        let pass = Pass(
            function.description, bindings: [.buffer(0): .buffer(output), .buffer(1): .value(grid.x)], library: library, grid: .threads(MTLSize(width: Int(grid.x), height: Int(grid.y), depth: 1)),
            cut: cut)
        let metrics = try await Renderer(device: device).run([isPlanned ? .plan(plan) : pass], measurePasses: true)
        #expect((metrics.passTimings.count > 1) == isCut)
        #expect(Set(metrics.passTimings.map(\.label)) == [function.description])
        #expect(try Set(output.values(UInt32.self, count: count)) == [1])
    }

    @Test func aTextureNamedInARecordIsReadAtTheLevelThePlanNames() async throws {
        let (device, library) = try await kernels()
        let output = try device.buffer([Float.nan])
        let plan = Pass.Plan(reading: [.seed: .array([0.25, 0.5] as [Float])], writing: [.digits: .buffer(output)], library: library) { _ in
            Program(
                resources: [
                    .init(source: .caller, content: .words(2)), .init(source: .scratch, content: .plane(scheduling_format_rgba16_float, side: 4, levels: 2)),
                    .init(source: .caller, content: .words(1), role: .digits)
                ],
                steps: [
                    .init(function: "filled", arguments: [.plane(1, .written, level: 2), .words(0, offset: 4)], grid: [2, 2]),
                    .init(function: "filled", arguments: [.plane(1, .written, level: 1), .words(0)], grid: [4, 4]),
                    .init(function: "taken", arguments: [.record([UInt64(Float(3).bitPattern), 0], naming: 1, level: 2, at: 8), .words(2, .written)])
                ])
        }
        _ = try await Renderer(device: device).run([.plan(plan)])
        #expect(try output.values(Float.self, count: 1) == [1.5])
    }

    @Test func drawsShareTheirTargetAndItsDepthUntilOneReadsWhatTheyDrew() async throws {
        let (device, library) = try await kernels()
        let output = try device.output(.rgba16, 4, 4)
        let layers: [SIMD2<Float>] = [[0.25, 0.5], [0.5, 4], [0.125, 0.125]]
        let plan = Pass.Plan(reading: [.seed: .array(layers)], writing: [.shown: .texture(output)], library: library) { _ in
            let ink = [scheduling_access.written, .updated, .updated].enumerated().map { layer, access in
                Program.Step(function: "inked", draw: .init(layer: UInt32(layer), target: .onto(1, access, clear: 0.25), depth: .onto(2, access, clear: 1)))
            }
            return Program(
                resources: [
                    .init(source: .caller, content: .words(6)), .init(source: .scratch, content: .plane(scheduling_format_rgba16_float, side: 4)),
                    .init(source: .scratch, content: .plane(scheduling_format_depth32_float, side: 4)), .init(source: .caller, content: .plane(scheduling_format_rgba16_float, side: 4), role: .shown)
                ], steps: ink + [.init(function: "doubled", arguments: [.plane(1)], draw: .init(layer: 0, target: .onto(3, .written, blend: .replaced)))])
        }
        _ = try await Renderer(device: device).run([.plan(plan)])
        #expect(try Set(output.raster(.rgba16).values.map(\.x)) == [1.75])
    }

    @Test func aPictureNobodyBoundComesBackAtTheSizeThePlanStates() async throws {
        let (device, library) = try await kernels()
        let copy = try device.output(.rgba16, 6, 6)
        let plan = Pass.Plan(reading: [.seed: .array([Float(0.5)])], making: [.shown], library: library) { _ in
            Program(
                resources: [.init(source: .caller, content: .words(1)), .init(source: .caller, content: .plane(scheduling_format_rgba16_float, side: 6), role: .shown)],
                steps: [.init(function: "filled", arguments: [.plane(1, .written), .words(0)], grid: [6, 6])])
        }
        _ = try await FrameRing.alone(on: device).submit { graph throws(RenderingError) in
            switch try graph.encode(plan)[Role.shown]?.texture {
            case let shown?: try graph.encode(.copy(from: shown, to: copy))
            case nil: throw .unmet(.requiredInput)
            }
        }.completion()
        #expect(try Set(copy.raster(.rgba16).values) == [SIMD4(repeating: 0.5)])
    }

    // --- [STREAMS]

    @Test func aPlanFollowsTheStateBeforeItAndNoneThatWasGivenUp() async throws {
        let (device, library) = try await kernels()
        let (renderer, stream) = (try Renderer(device: device), Pass.Plan.Stream())
        func appended(_ digits: UInt32..., at step: Int? = nil, as identity: UInt64 = 1) async throws -> UInt32? {
            _ = try await renderer.run(digits.map { digit in .plan(.appending(digit, on: stream, at: step, as: identity, from: library)) })
            return try number(on: stream)
        }
        let kept = try await [appended(1, 2, 3), appended(4)]
        stream.removeAll()
        let afterwards = try await [appended(5), appended(6, at: 0), appended(7, at: 1), appended(8, at: 1), appended(9, as: 2)]
        #expect(kept + afterwards == [123, 1_234, 5, 6, 67, 68, 9])
    }

    @Test func theStatesOfAStreamAreReadInTheGraphThatTakesItsSteps() async throws {
        let (device, library) = try await kernels()
        let (stream, output) = (Pass.Plan.Stream(), try device.buffer([0, 0] as [UInt32]))
        let steps = ([1, 2, 3] as [UInt32]).enumerated().map { step, digit in Pass.Plan.appending(digit, on: stream, at: step, from: library) }
        try stream.allocate(steps[0], on: device)
        _ = try await FrameRing.alone(on: device).submit { graph throws(RenderingError) in
            _ = try steps.map { step throws(RenderingError) in try graph.encode(step) }
            let (before, current) = stream.states(of: Role.digits, at: 2)
            _ = try [before, current].enumerated().map { place, state throws(RenderingError) in
                switch state?.buffer {
                case let buffer?: try graph.encode(.copy(from: buffer, to: output, size: 4, targetOffset: 4 * place))
                case nil: throw .unmet(.requiredInput)
                }
            }
        }.completion()
        #expect(try output.values(UInt32.self, count: 2) == [12, 123])
    }

    @Test(arguments: [false, true]) func submissionsThatOverlapOnAStreamFollowOneAnother(isAwaited: Bool) async throws {
        let (device, library) = try await kernels()
        let (renderer, stream, executor) = (try Renderer(device: device), Pass.Plan.Stream(), ManualExecutor())
        @Sendable func pass(_ digit: UInt32) -> Pass {
            let plan = Pass.Plan.appending(digit, on: stream, from: library)
            return isAwaited ? .awaiting { _, _ in [.plan(plan)] } : .plan(plan)
        }
        _ = try await renderer.run([pass(1)])
        _ = try await renderer.run([pass(2)])
        let sent = try await renderer.offscreen.inTurn { () async throws(RenderingError) in
            let sent = ([3, 4] as [UInt32]).map { digit in Task(executorPreference: executor) { try await renderer.run([pass(digit)]) } }
            executor.runUntilIdle()
            return sent
        }
        executor.release()
        _ = try await (sent[0].value, sent[1].value)
        #expect(try number(on: stream) == 1_234)
    }

    @Test(.timeLimit(.minutes(1))) func aPassMayAwaitWorkOnTheRingItsProgramRunsOn() async throws {
        let (device, library) = try await kernels()
        let (renderer, stream) = (try Renderer(device: device), Pass.Plan.Stream())
        let awaited = Pass.awaiting { _, ring async throws(RenderingError) in
            _ = try await ring.submit { _ in }.completion()
            return [.plan(.appending(2, on: stream, from: library))]
        }
        _ = try await renderer.run([.plan(.appending(1, on: stream, from: library)), awaited])
        #expect(try number(on: stream) == 12)
    }

    @Test func aStateIsGivenUpOnceAFrameOfItsRingIsLost() async throws {
        let (device, library) = try await kernels()
        let (renderer, stream, limit) = (try Renderer(device: device), Pass.Plan.Stream(), Duration.milliseconds(200))
        let ring = try FrameRing.alone(on: device, limit: limit)
        func appended(_ digit: UInt32) async throws -> UInt32? {
            _ = try await renderer.submit([.plan(.appending(digit, on: stream, from: library))], on: ring).completion()
            return try number(on: stream)
        }
        let kept = try await [appended(1), appended(2)]
        try await ring.faulted(after: limit, behind: #require(device.makeSharedEvent()))
        let afterwards = try await appended(3)
        #expect(kept + [afterwards] == [1, 12, 3])
    }

    // --- [REFUSALS]

    @Test(
        arguments: [
            ("stops", 3, .refused(.init(.outside(0...8), at: "stops[2]", stating: "stops is 9, and takes 0 to 8"))),
            ("reach", 0, .refused(.init(.outside(0...8), at: "reach", stating: "reach is 9, and takes 0 to 8"))), (nil, 0, .unavailable(.plan))
        ] as [(StaticString?, UInt32, RenderingError)]) func aRefusedPlanNamesThePlaceAndItsLimits(control: StaticString?, row: UInt32, expected: RenderingError) async throws
    {
        let renderer = try Renderer(device: GPU.current.device)
        let plan = Pass.Plan(reading: [:] as [Role: Pass.Plan.Resource?]) { _, _, _, refusal in
            unsafe refusal?.pointee = scheduling_refusal(control: control.map { control in unsafe Sheet.name(control) }, value: 9, least: 0, most: 8, row: row, reserved: 0)
            return 0
        }
        await #expect(throws: expected) { try await renderer.run([.plan(plan)]) }
    }

    @Test(
        arguments: [
            ([:], [:], .unmet(.requiredInput)), ([.seed: .bytes([1, 0])], [:], .unmet(.matchingExtent)), ([.seed: .bytes([1, 0, 0, 0])], [.digits: .bytes([0, 0, 0, 0])], .unmet(.matchingExtent))
        ] as [([Role: Pass.Plan.Resource], [Role: Pass.Plan.Resource], RenderingError)]) func aPlanRunsOnlyOverWhatHoldsAllItStates(
            reading: [Role: Pass.Plan.Resource], writing: [Role: Pass.Plan.Resource], expected: RenderingError
        ) async throws
    {
        let (device, library) = try await kernels()
        let renderer = try Renderer(device: device)
        let plan = Pass.Plan(reading: reading.mapValues(Optional.some), writing: writing, library: library) { _ in
            Program(
                resources: [.init(source: .caller, content: .words(1)), .init(source: .caller, content: .words(1), role: .digits)],
                steps: [.init(function: "begun", arguments: [.words(0), .words(1, .written)])])
        }
        await #expect(throws: expected) { try await renderer.run([.plan(plan)]) }
    }
}
