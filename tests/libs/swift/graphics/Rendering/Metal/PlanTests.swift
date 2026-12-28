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
    kernel void appended(constant uint& digit [[buffer(0)]], device uint& number [[buffer(1)]], constant uint& before [[buffer(2)]]) { number = before * 10 + digit; }
    """

@safe private struct Sheet {
    private var free: UnsafeMutableRawPointer

    init(after start: UnsafeMutableRawPointer) { unsafe free = start + MemoryLayout<scheduling_plan>.stride }

    mutating func list<Element>(_ elements: [Element]) -> UnsafePointer<Element> {
        let first = unsafe free.alignedUp(for: Element.self).bindMemory(to: Element.self, capacity: elements.count)
        unsafe first.initialize(from: elements, count: elements.count)
        unsafe free = UnsafeMutableRawPointer(first + elements.count)
        return unsafe UnsafePointer(first)
    }

    func length(from start: UnsafeMutableRawPointer) -> Int { unsafe free - start }
}

extension Pass.Plan {
    fileprivate static func appending(_ digit: UInt32, on stream: Stream, at step: Int? = nil, from library: Pass.Library) -> Self {
        Self(reading: [PlanTests.Role.digit: .array([digit])], stream: stream, step: step, library: library) { request, storage, _, _ in
            let isKept = unsafe request.pointee.kept & 1 == 1
            return unsafe storage.map { storage in unsafe write(appending: isKept, at: storage) } ?? 0
        }
    }

    private static func write(appending isKept: Bool, at storage: UnsafeMutableRawPointer) -> Int {
        var sheet = unsafe Sheet(after: storage)
        let bound = ([(.caller, .digit), (.next, .number), (.previous, .number)] as [(source: scheduling_source, role: PlanTests.Role)]).prefix(isKept ? 3 : 2)
        let resources = unsafe bound.map { source, role in
            var resource = unsafe scheduling_resource()
            unsafe (resource.kind, resource.source, resource.role, resource.bytes, resource.identity) = (.buffer, source, role.rawValue, 4, 1)
            return unsafe resource
        }
        let arguments = unsafe bound.indices.map { index in
            var argument = unsafe scheduling_argument()
            unsafe (argument.kind, argument.slot, argument.resource, argument.access) = (.buffer, UInt32(index), UInt32(index + 1), index == 1 ? .written : .read)
            return unsafe argument
        }
        let function: StaticString = isKept ? "appended" : "begun"
        let pass = unsafe scheduling_pass(
            function: UnsafeRawPointer(function.utf8Start).assumingMemoryBound(to: CChar.self), linked: nil, linked_count: 0, chain: nil, constants: nil, constant_count: 0,
            arguments: sheet.list(arguments), argument_count: arguments.count, draw: nil, grid: (1, 1, 1), origin: (0, 0, 0), unit: .threads, group: (0, 0, 0), cut: [], counted: 0, counted_offset: 0,
            weight: 0, block: 0)
        var plan = unsafe scheduling_plan()
        unsafe (plan.resources, plan.resource_count, plan.passes, plan.pass_count) = (sheet.list(resources), resources.count, sheet.list([pass]), 1)
        unsafe storage.storeBytes(of: plan, as: scheduling_plan.self)
        return unsafe sheet.length(from: storage)
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct PlanTests {
    enum Role: UInt32 {
        case digit
        case number
    }

    private func kernels() async throws -> (device: any MTLDevice, library: Pass.Library) {
        let device = try GPU.current.device
        return (device, .pipeline(try await PipelineLibrary.compiled(from: shaders, on: device)))
    }

    private func number(on stream: Pass.Plan.Stream) throws -> UInt32? { try stream.states(of: Role.number).current?.buffer?.values(UInt32.self, count: 1).first }

    @Test func theStatesOfAStreamAreReadInTheGraphThatTakesItsSteps() async throws {
        let (device, library) = try await kernels()
        let (stream, output) = (Pass.Plan.Stream(), try device.buffer([0, 0] as [UInt32]))
        let steps = ([1, 2, 3] as [UInt32]).enumerated().map { step, digit in Pass.Plan.appending(digit, on: stream, at: step, from: library) }
        try stream.allocate(steps[0], on: device)
        _ = try await FrameRing.alone(on: device).submit { graph throws(RenderingError) in
            _ = try steps.map { step throws(RenderingError) in try graph.encode(step) }
            let (before, current) = stream.states(of: Role.number, at: 2)
            _ = try [before, current].enumerated().map { place, state throws(RenderingError) in
                switch state?.buffer {
                case let buffer?: try graph.encode(.copy(from: buffer, to: output, size: 4, targetOffset: 4 * place))
                case nil: throw .unmet(.requiredInput)
                }
            }
        }.completion()
        #expect(try output.values(UInt32.self, count: 2) == [12, 123])
    }

    @Test func awaitedPlansThatOverlapOnAStreamFollowOneAnother() async throws {
        let (device, library) = try await kernels()
        let (renderer, stream, executor) = (try Renderer(device: device), Pass.Plan.Stream(), ManualExecutor())
        @Sendable func pass(_ digit: UInt32) -> Pass { .awaiting { _, _ in [.plan(.appending(digit, on: stream, from: library))] } }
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
}
