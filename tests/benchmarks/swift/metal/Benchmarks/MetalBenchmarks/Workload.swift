internal import Benchmark
internal import BenchmarkSupport
internal import Effects
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering

// --- [VALUES] --------------------------------------------------------------------------

internal enum MetalMetrics {
    internal static let gpuNs = named("gpu_ns")
    internal static let encodeNs = named("encode_ns")
    internal static let gpuBytes = named("gpu_bytes")
    internal static let gpuCreatedBytes = named("gpu_created_bytes")
    internal static let gpuAllocatedBytes = named("gpu_allocated_bytes")
    internal static let gpuPasses = named("gpu_passes")
    internal static let archiveBytes = named("pipeline_archive_bytes")
    internal static let libraryBytes = named("library_bytes")

    fileprivate static let frame = [gpuNs, encodeNs, gpuBytes, gpuCreatedBytes, gpuAllocatedBytes, gpuPasses]

    fileprivate static func pass(_ name: String) -> BenchmarkMetric { named("pass_\(name)_ns") }

    private static func named(_ name: String) -> BenchmarkMetric { .custom(name, useScalingFactor: false) }
}

// --- [TYPES] ---------------------------------------------------------------------------

internal struct WrongPicture: Error {
    internal let name: String
    internal let step: Int
    internal let claims: [Claim]
}

internal enum FrameFailure: Error {
    case intervalMissing(name: String, start: CFTimeInterval, end: CFTimeInterval)
    case framesOverlap(name: String, start: CFTimeInterval, previousEnd: CFTimeInterval)
    case passesDiffer(name: String, expected: [String], timed: [String])
}

internal struct Workload<Drawn: Sendable>: Sendable {
    fileprivate struct Frame: Sendable {
        let step: Int
        let ticket: GPUSubmission
        let drawn: Drawn
        let recording: Duration?
    }

    fileprivate struct Turn {
        let step: Int
        let last: Drawn?
        let ring: FrameRing
        let label: String
        let isTimed: Bool
    }

    fileprivate let submit: @Sendable (Turn) async throws(RenderingError) -> Frame
    fileprivate let answer: @Sendable (_ step: Int, _ drawn: Drawn, _ last: Picture?, _ read: Readback) async throws(any Error) -> (claims: [Claim], picture: Picture?)

    internal init(
        draw: @escaping @Sendable (_ step: Int, _ last: Drawn?, _ graph: inout PassGraph) throws(RenderingError) -> Drawn,
        answer: @escaping @Sendable (_ step: Int, _ drawn: Drawn, _ read: Readback) async throws(any Error) -> [Claim]
    ) {
        submit = { turn async throws(RenderingError) in try await Self.recorded(turn, draw) }
        self.answer = { step, drawn, _, read in (try await answer(step, drawn, read), nil) }
    }

    private static func recorded(_ turn: Turn, _ draw: (Int, Drawn?, inout PassGraph) throws(RenderingError) -> Drawn) async throws(RenderingError) -> Frame {
        let clock = ContinuousClock()
        var recorded: (drawn: Drawn, recording: Duration)?
        let ticket = try await turn.ring.submit(label: turn.label, retainsResources: turn.isTimed) { graph throws(RenderingError) in
            let start = clock.now
            let drawn = try draw(turn.step, turn.last, &graph)
            recorded = (drawn, start.duration(to: clock.now))
        }
        return switch recorded {
        case let recorded?: Frame(step: turn.step, ticket: ticket, drawn: recorded.drawn, recording: recorded.recording)
        case nil: throw .unmet(.parameters)
        }
    }
}

extension Workload where Drawn == Void {
    internal init(
        into output: any MTLTexture, repeats: Bool = false, draw: @escaping @Sendable (_ step: Int, _ graph: inout PassGraph) throws(RenderingError) -> Void,
        answer: @escaping @Sendable (_ step: Int, _ picture: Picture) throws(any Error) -> [Claim]
    ) {
        submit = { turn async throws(RenderingError) in try await Self.recorded(turn) { step, _, graph throws(RenderingError) in try draw(step, &graph) } }
        self.answer = { step, _, last, read in
            let picture = try await read(output)
            let moved = repeats ? nil : last.map { last in Claim("share of texels that moved since the frame before", picture.share(differingFrom: last, by: 0), in: 1e-4...1) }
            return (try answer(step, picture) + [moved].compactMap(\.self), picture)
        }
    }

    internal init(
        from sources: [any MTLTexture], into output: any MTLTexture, answer: @escaping @Sendable (_ source: Picture, _ output: Picture) -> [Claim],
        draw: @escaping @Sendable (_ source: any MTLTexture, _ step: Int, _ graph: inout PassGraph) throws(RenderingError) -> Void
    ) {
        self.init(into: output) { step, graph throws(RenderingError) in
            try draw(sources[cycling: step], step, &graph)
        } answer: { step, picture in
            let source = try Picture(sources[cycling: step])
            return answer(source, picture)
        }
    }

    internal init(
        measuringPasses: Bool = false, passes: @escaping @Sendable (_ step: Int) throws(RenderingError) -> [Pass],
        answer: @escaping @Sendable (_ step: Int, _ read: Readback) async throws(any Error) -> [Claim]
    ) {
        submit = { turn async throws(RenderingError) in
            let renderer = try Renderer.shared(for: turn.ring.device)
            let ticket = try await renderer.submit(passes(turn.step), on: turn.ring, bundle: EffectLibrary.bundle, label: turn.label, measurePasses: measuringPasses && turn.isTimed)
            return Frame(step: turn.step, ticket: ticket, drawn: (), recording: nil)
        }
        self.answer = { step, _, _, read in (try await answer(step, read), nil) }
    }
}

private struct Line<Drawn: Sendable>: Sendable {
    let name: String
    let workload: Workload<Drawn>
    let ring: FrameRing
    let turns: any MTLEvent

    init(_ name: String, _ workload: Workload<Drawn>, on device: any MTLDevice) throws(RenderingError) {
        (self.name, self.workload) = (name, workload)
        ring = try FrameRing(device: device, label: "MetalBench.\(name)")
        turns =
            switch device.makeEvent() {
            case let event?: event
            case nil: throw .unavailable(.device)
            }
    }

    func submit(_ step: Int, after last: Drawn?, isTimed: Bool) async throws(RenderingError) -> Workload<Drawn>.Frame {
        ring.commandQueue.waitForEvent(turns, value: UInt64(step))
        let frame = try await workload.submit(.init(step: step, last: last, ring: ring, label: name, isTimed: isTimed))
        ring.commandQueue.signalEvent(turns, value: UInt64(step + 1))
        return frame
    }

    func open(isTimed: Bool) async throws(RenderingError) -> Workload<Drawn>.Frame {
        let first = try await submit(0, after: nil, isTimed: true)
        _ = try await first.ticket.completion()
        let second = try await submit(1, after: first.drawn, isTimed: true)
        _ = try await second.ticket.completion()
        let held = [first, second].compactMap(\.ticket.retentions?.allocations).joined()
        let layout = try await ring.submit(label: "Layout") { graph throws(RenderingError) in try graph.optimizeForGPU(held.compactMap { allocation in allocation as? any MTLTexture }) }
        _ = try await layout.completion()
        return try await submit(2, after: second.drawn, isTimed: isTimed)
    }
}

private actor Session<Drawn: Sendable> {
    private let line: Line<Drawn>
    private let passes: [String: String]
    private let isTimed: Bool
    private let renderer: Renderer
    private let known = NSHashTable<AnyObject>.weakObjects()
    private var inFlight: Workload<Drawn>.Frame
    private var gpuEnd: CFTimeInterval = 0
    private var allocated = 0

    init(_ name: String, _ workload: Workload<Drawn>, passes: [String: String], isTimed: Bool) async throws(any Error) {
        renderer = try Renderer.shared
        line = try Line(name, workload, on: renderer.device)
        (self.passes, self.isTimed) = (passes, isTimed)
        inFlight = try await line.open(isTimed: isTimed)
        try await settle(after: median(of: 8), rounds: 12)
    }

    // --- [FRAMES]

    private func settle(after previous: Int, rounds: Int) async throws(any Error) {
        let current = try await median(of: 8)
        switch rounds {
        case 1... where Double(abs(current - previous)) > 0.05 * Double(max(current, previous)): try await settle(after: current, rounds: rounds - 1)
        default: ()
        }
    }

    private func median(of remaining: Int, _ held: [Int] = []) async throws(any Error) -> Int {
        switch remaining {
        case 0: held.sorted()[held.count / 2]
        default: try await median(of: remaining - 1, held + [advance()])
        }
    }

    func advance(_ benchmark: Benchmark? = nil) async throws(any Error) -> Int {
        let frame = inFlight
        inFlight = try await line.submit(frame.step + 1, after: frame.drawn, isTimed: isTimed)
        let metrics = try await frame.ticket.completion()
        benchmark?.stopMeasurement()
        let gpuNs = try nanoseconds(metrics)
        let values = try isTimed ? costs(of: frame, metrics, gpuNs) : []
        values.forEach { metric, value in benchmark?.measurement(metric, value) }
        return gpuNs
    }

    // --- [METRICS]

    private func nanoseconds(_ metrics: GPUCommitMetrics) throws(FrameFailure) -> Int {
        let previousEnd = exchange(&gpuEnd, with: metrics.gpuEndTime)
        let nanoseconds = Int(exactly: (metrics.gpuTime * 1e9).rounded())
        return switch nanoseconds {
        case _ where metrics.gpuStartTime < previousEnd: throw .framesOverlap(name: line.name, start: metrics.gpuStartTime, previousEnd: previousEnd)
        case let value? where metrics.gpuStartTime > 0 && value > 0: value
        default: throw .intervalMissing(name: line.name, start: metrics.gpuStartTime, end: metrics.gpuEndTime)
        }
    }

    private func costs(of frame: Workload<Drawn>.Frame, _ metrics: GPUCommitMetrics, _ gpuNs: Int) throws(FrameFailure) -> [(metric: BenchmarkMetric, value: Int)] {
        let held = frame.ticket.retentions?.allocations
        let created = held?.filter { allocation in !known.contains(allocation) }
        created?.forEach { allocation in known.add(allocation) }
        let before = exchange(&allocated, with: renderer.device.currentAllocatedSize)
        let kept = max(0, allocated - before)
        let costs: [(metric: BenchmarkMetric, value: Int?)] = [
            (MetalMetrics.gpuNs, gpuNs), (MetalMetrics.encodeNs, frame.recording.map { recording in Int(recording / .nanoseconds(1)) }), (MetalMetrics.gpuBytes, held.map { held in size(of: held) }),
            (MetalMetrics.gpuCreatedBytes, created.map { created in size(of: created) }), (MetalMetrics.gpuAllocatedBytes, held.map { _ in kept }),
            (MetalMetrics.gpuPasses, passes.isEmpty ? nil : passes.count)
        ]
        return try costs.compactMap { metric, value in value.map { value in (metric, value) } } + times(of: metrics.passTimings)
    }

    private func times(of timings: [PassTiming]) throws(FrameFailure) -> [(metric: BenchmarkMetric, value: Int)] {
        let times = timings.compactMap { timing -> (metric: BenchmarkMetric, value: Int)? in
            let nanoseconds = timing.duration.map { duration in Int(duration / .nanoseconds(1)) } ?? 0
            return nanoseconds > 0 ? passes[timing.label].map { name in (MetalMetrics.pass(name), nanoseconds) } : nil
        }
        return switch times.count == passes.count && Set(timings.map(\.label)) == Set(passes.keys) {
        case true: times
        case false: throw .passesDiffer(name: line.name, expected: passes.keys.sorted(), timed: timings.map(\.label))
        }
    }

    // --- [ANSWER]

    func finish() async throws(any Error) {
        let last = try await check(inFlight, after: nil)
        _ = try await check(line.submit(inFlight.step + 1, after: inFlight.drawn, isTimed: false), after: last)
    }

    private func check(_ frame: Workload<Drawn>.Frame, after last: Picture?) async throws(any Error) -> Picture? {
        _ = try await frame.ticket.completion()
        let (claims, picture) = try await line.workload.answer(frame.step, frame.drawn, last, Readback(renderer: renderer))
        try hold(claims, for: line.name, at: frame.step)
        return picture
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal func hold(_ claims: [Claim], for name: String, at step: Int) throws(WrongPicture) {
    let wrong = claims.filter { claim in !claim.holds }
    switch claims.isEmpty || !wrong.isEmpty {
    case true: throw WrongPicture(name: name, step: step, claims: wrong)
    case false: ()
    }
}

extension Benchmark {
    internal func afterMeasuring<Fixture: Sendable>(_: Fixture.Type, _ check: @escaping @Sendable (Fixture) async throws(any Error) -> Void) {
        releaseFixture(Fixture.self) { benchmark, fixture in
            switch benchmark.failureReason {
            case nil: try await withTaskCancellationShield { try await check(fixture) }
            case .some: ()
            }
        }
    }
}

private func size(of allocations: [any MTLAllocation]) -> Int { allocations.reduce(0) { total, allocation in total + allocation.allocatedSize } }

internal func prepareOnGPU<Value: Sendable>(on device: any MTLDevice, label: String, _ encode: (inout PassGraph) throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
    let ring = try FrameRing(device: device, depth: .double, label: "MetalBench.Setup.\(label)")
    var prepared: Value?
    let submission = try await ring.submit(label: label) { graph throws(RenderingError) in prepared = try encode(&graph) }
    _ = try await submission.completion()
    return switch prepared {
    case let value?: value
    case nil: throw RenderingError.unmet(.parameters)
    }
}

extension PassGraph {
    internal mutating func optimizeForGPU(_ textures: [any MTLTexture]) throws(RenderingError) {
        let shared = Dictionary(textures.filter { $0.storageMode == .shared }.map { (ObjectIdentifier($0), $0) }) { first, _ in first }.values
        try computePass(label: "Layout", usages: shared.map { PassResourceUsage(resource: $0, access: .readWrite(stages: .blit)) }) { pass throws(RenderingError) in
            shared.forEach { pass.encoder.optimizeContents(forGPUAccess: $0) }
        }
    }
}

extension Array { internal subscript(cycling step: Int) -> Element { self[step % count] } }

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerMetalWorkload<Drawn: Sendable>(
    _ name: String, tags: [String: String] = [:], at resolution: Resolution = .fullHD, passes: [String: String] = [:],
    build: @escaping @Sendable (Resolution) async throws(RenderingError) -> Workload<Drawn>
) {
    let measurement = BenchmarkSupport.Measurement.current
    let isTimed = measurement == .timed
    let tags = tags.merging(["resolution": resolution.label]) { stated, _ in stated }
    let metrics = MetalMetrics.frame + passes.values.sorted().map(MetalMetrics.pass)
    Benchmark(name, configuration: measurement.configuration(tags: tags, timing: metrics)) { (benchmark: Benchmark, session: Session<Drawn>) in
        _ = try await session.advance(benchmark)
    } setup: {
        try await Session(name, build(resolution), passes: passes, isTimed: isTimed)
    }?.afterMeasuring(Session<Drawn>.self) { session in try await session.finish() }
}
