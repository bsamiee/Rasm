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

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct PlanTests: Sendable {
    private enum Role: UInt32 { case digit, number }

    private let stream = Pass.Plan.Stream()
    private let kernels: PipelineLibrary

    init() async throws { kernels = try await PipelineLibrary.compiled(from: shaders, on: GPU.current.device) }

    private var number: UInt32? { get throws(AllocationError) { try stream.submitted.states(of: Role.number).current?.buffer?.values(UInt32.self, count: 1).first } }

    private func appending(_ digit: UInt32, at step: Int? = nil) -> Pass.Plan {
        Pass.Plan(reading: [Role.digit: .array([digit])], stream: stream, step: step, library: .pipeline(kernels)) { request, storage, _, _ in
            let isKept = unsafe request.pointee.kept & 1 == 1
            return unsafe storage.map { storage in unsafe Self.write(appending: isKept, at: storage) } ?? 0
        }
    }

    private static func write(appending isKept: Bool, at storage: UnsafeMutableRawPointer) -> Int {
        var free = unsafe storage + MemoryLayout<scheduling_plan>.stride
        func list<Element>(_ elements: [Element]) -> UnsafePointer<Element> {
            let first = unsafe free.alignedUp(for: Element.self).bindMemory(to: Element.self, capacity: elements.count)
            unsafe first.initialize(from: elements, count: elements.count)
            unsafe free = UnsafeMutableRawPointer(first + elements.count)
            return unsafe UnsafePointer(first)
        }
        let bound: [(source: scheduling_source, role: Role)] = [(.caller, .digit), (.next, .number)] + (isKept ? [(.previous, .number)] : [])
        let resources = unsafe bound.map { source, role in
            var resource = unsafe scheduling_resource()
            unsafe (resource.kind, resource.source, resource.role, resource.bytes, resource.identity) = (.buffer, source, role.rawValue, UInt64(MemoryLayout<UInt32>.stride), 1)
            return unsafe resource
        }
        let arguments = unsafe bound.enumerated().map { index, binding in
            var argument = unsafe scheduling_argument()
            unsafe (argument.kind, argument.slot, argument.resource, argument.access) = (.buffer, UInt32(index), UInt32(index + 1), binding.source == .next ? .written : .read)
            return unsafe argument
        }
        let function: StaticString = isKept ? "appended" : "begun"
        let pass = unsafe scheduling_pass(
            function: UnsafeRawPointer(function.utf8Start).assumingMemoryBound(to: CChar.self), linked: nil, linked_count: 0, chain: nil, constants: nil, constant_count: 0, arguments: list(arguments),
            argument_count: arguments.count, draw: nil, grid: (1, 1, 1), origin: (0, 0, 0), unit: .threads, group: (0, 0, 0), cut: [], counted: 0, counted_offset: 0, weight: 0, block: 0)
        var plan = unsafe scheduling_plan()
        unsafe (plan.resources, plan.resource_count, plan.passes, plan.pass_count) = (list(resources), resources.count, list([pass]), 1)
        unsafe storage.storeBytes(of: plan, as: scheduling_plan.self)
        return unsafe free - storage
    }

    // --- [STREAMS]

    @Test func theStatesOfAStreamAreReadInTheGraphThatTakesItsSteps() async throws {
        let output = try kernels.device.buffer([UInt32(0), 0])
        let steps = [UInt32(1), 2, 3].enumerated().map { step, digit in appending(digit, at: step) }
        _ = try await FrameRing.alone(on: kernels.device).submit { graph throws(RenderingError) in
            _ = try steps.map { step throws(RenderingError) in try graph.encode(step) }
            let (before, current) = stream.recorded(in: graph).states(of: Role.number, at: steps.count - 1)
            let stride = MemoryLayout<UInt32>.stride
            _ = try [before, current].enumerated().map { place, state throws(RenderingError) in
                switch state?.buffer {
                case let buffer?: try graph.encode(.copy(from: buffer, to: output, size: stride, targetOffset: stride * place))
                case nil: throw .unmet(.requiredInput)
                }
            }
        }.completion()
        #expect(try output.values(UInt32.self, count: 2) == [12, 123])
    }

    @Test func awaitedPlansThatOverlapOnAStreamFollowOneAnother() async throws {
        let (renderer, executor) = (try Renderer(device: kernels.device), ManualExecutor())
        @Sendable func pass(_ digit: UInt32) -> Pass { .awaiting { _, _ in [.plan(appending(digit))] } }
        _ = try await renderer.run([pass(1)])
        _ = try await renderer.run([pass(2)])
        let sent = try await renderer.offscreen.inTurn { () async throws(RenderingError) in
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
}
