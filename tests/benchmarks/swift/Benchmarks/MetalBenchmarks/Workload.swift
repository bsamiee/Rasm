internal import BenchmarkSupport
internal import Effects
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

struct Workload: Sendable {
    fileprivate let operation: String
    fileprivate let regime: String
    let prepare: @Sendable (Stage) async throws(any Error) -> @Sendable (_ step: Int) throws(RenderingError) -> [Pass]

    private var costs: Set<BenchmarkSupport.Measurement> = [.timed]
    fileprivate var size = Stage.fullHD
    fileprivate var subject = Stage.Subject.photograph
    fileprivate var timedPasses = 0
    fileprivate var answer: (@Sendable (Stage, Raster<SIMD4<Float16>>, Int) async throws(any Error) -> Bool)?
    fileprivate var ranges: (light: ClosedRange<Double>, detail: ClosedRange<Double>, changed: ClosedRange<Double>) = (0.9...1.1, 0.5...2, 0.5...1)
}

extension Workload {
    init(
        passes operation: Any.Type, _ regime: String, timingPasses: Int = 0, _ prepare: @escaping @Sendable (Stage) async throws(any Error) -> @Sendable (_ step: Int) throws(RenderingError) -> [Pass]
    ) { self.init(operation: String(describing: operation), regime: regime, prepare: prepare, timedPasses: timingPasses) }

    init(_ type: Any.Type, _ regime: String, draw prepare: @escaping @Sendable (Stage) async throws(any Error) -> @Sendable (_ step: Int, _ graph: inout PassGraph) throws(RenderingError) -> Void) {
        let operation = String(describing: type)
        self.init(
            operation: operation, regime: regime,
            prepare: { stage in
                let draw = try await prepare(stage)
                return { step in [.recorded(operation) { graph throws(RenderingError) in try draw(step, &graph) }] }
            })
    }

    init<Drawn: ComputeEffect>(_ regime: String, from start: Double = 0, effect make: @escaping @Sendable (Stage) async throws(any Error) -> Drawn) {
        self.init(Drawn.self, regime) { stage in
            let effect = try await make(stage)
            let (session, frame) = (ComputeEffectSession(device: stage.device), EffectFrame(covering: stage.output))
            return { step, graph throws(RenderingError) in
                let textures = EffectTextures(source: stage.photograph(at: step), destination: stage.output, session: session)
                try graph.encode(effect, textures, in: frame.at(start + Stage.time(at: step)))
            }
        }
    }

    init(_ effect: some ComputeEffect, _ regime: String, from start: Double = 0) { self.init(regime, from: start) { _ in effect } }

    func shows(
        _ subject: Stage.Subject? = nil, size: SIMD2<Int>? = nil, moving costs: Set<BenchmarkSupport.Measurement>? = nil, light: ClosedRange<Double>? = nil, detail: ClosedRange<Double>? = nil,
        changed: ClosedRange<Double>? = nil, answer: (@Sendable (Stage, Raster<SIMD4<Float16>>, Int) async throws(any Error) -> Bool)? = nil
    ) -> Self {
        Self(
            operation: operation, regime: regime, prepare: prepare, costs: costs ?? self.costs, size: size ?? self.size, subject: subject ?? self.subject, timedPasses: timedPasses,
            answer: answer ?? self.answer, ranges: (light ?? ranges.light, detail ?? ranges.detail, changed ?? ranges.changed))
    }

    func register() {
        BenchmarkCase<Frames, Frames.Cost>(
            operation, regime, size.x * size.y, "pixels", moves: costs, timedBy: [.init("gpu_ns", \.gpuNs), .init("gpu_peak_bytes", \.peakBytes), .init("gpu_allocated_bytes", \.allocatedBytes)],
            input: { _ in try await Frames(of: self) }, run: .asynchronous { frames in try await frames.next() }
        ) { frames, _ in try await frames.check() }.register { frames in try await frames.close() }
    }
}

private actor Frames {
    struct Cost: Sendable {
        let gpuNs: Int
        let peakBytes: Int
        let allocatedBytes: Int
    }

    enum Fault: Error {
        case unsettled
        case untimed(GPUCommitMetrics, after: Double, step: Int)
        case wrongPicture(String, String, step: Int, light: Double, detail: Double, changed: Double)
        case cleanup(any Error, RenderingError)
    }

    private let workload: Workload
    private let stage: Stage
    private let passes: @Sendable (_ step: Int) throws(RenderingError) -> [Pass]
    private let ring: FrameRing
    private let turns: any MTLEvent
    private let supplied: Int

    private var submitted = 0
    private var pending: (step: Int, ticket: GPUSubmission)?
    private var ended: Double = 0
    private var peak = 0
    private var settled = 0

    init(of workload: Workload) async throws(any Error) {
        self.workload = workload
        stage = try await Stage(workload.size, showing: workload.subject)
        passes = try await workload.prepare(stage)
        ring = stage.renderer.offscreen
        turns =
            switch stage.device.makeEvent() {
            case let event?: event
            case nil: throw RenderingError.unavailable(.device)
            }
        supplied = stage.device.currentAllocatedSize
        do { settled = try await settledAllocation(samples: 8, retries: 64) } catch {
            let failure = error
            do throws(RenderingError) { try await close() } catch { throw Fault.cleanup(failure, error) }
            throw failure
        }
    }

    // --- [SAMPLING]

    func next() async throws(any Error) -> Cost {
        let nanoseconds = try await finish(advancing: true)
        let held = stage.device.currentAllocatedSize
        peak = max(peak, held - supplied)
        return Cost(gpuNs: nanoseconds, peakBytes: peak, allocatedBytes: max(0, held - settled))
    }

    private func settledAllocation(samples: Int, retries: Int) async throws(any Error) -> Int {
        pending = try await submit()
        let timings = AsyncThrowingStream<Int, any Error>(unfolding: { try await self.next().gpuNs })
        let medians = AsyncThrowingStream<Int, any Error> {
            let times = try await timings.prefix(samples).reduce(into: [Int]()) { times, sample in times.append(sample) }
            try Task.checkCancellation()
            return times.sorted()[samples / 2]
        }
        var previous = 0
        let stable = try await medians.prefix(retries + 1).contains { current in
            let before = exchange(&previous, with: current)
            return Double(abs(current - before)) <= 0.05 * Double(before)
        }
        try Task.checkCancellation()
        return if stable { stage.device.currentAllocatedSize } else { throw Fault.unsettled }
    }

    private func submit() async throws(any Error) -> (step: Int, ticket: GPUSubmission) {
        try Task.checkCancellation()
        let step = submitted
        ring.commandQueue.waitForEvent(turns, value: UInt64(step))
        let ticket = try await stage.renderer.submit(passes(step), on: ring, bundle: EffectLibrary.bundle, measurePasses: workload.timedPasses > 0)
        submitted += 1
        ring.commandQueue.signalEvent(turns, value: UInt64(submitted))
        return (step, ticket)
    }

    private func finish(advancing: Bool = false) async throws(any Error) -> Int {
        let frame =
            switch pending {
            case let frame?: frame
            case nil: throw Fault.unsettled
            }
        pending = advancing ? try await submit() : nil
        let metrics = try await withTaskCancellationShield { try await frame.ticket.completion() }
        try Task.checkCancellation()
        let ordered = metrics.gpuStartTime.isFinite && metrics.gpuStartTime >= ended && metrics.gpuEndTime.isFinite && metrics.idleTime.isFinite && metrics.idleTime >= 0
        let timed = workload.timedPasses == 0 || metrics.passTimings.count == workload.timedPasses && metrics.passTimings.allSatisfy { timing in timing.duration != nil }
        let nanoseconds =
            switch Int(exactly: (metrics.gpuTime * 1e9).rounded()) {
            case let value? where ordered && timed && value > 0: value
            default: throw Fault.untimed(metrics, after: ended, step: frame.step)
            }
        ended = metrics.gpuEndTime
        return nanoseconds
    }

    // --- [ANSWER]

    func check() async throws(any Error) -> Bool {
        _ = try await finish()
        _ = try await stage.renderer.run([.copy(from: stage.picture(.rgba16) { _ in SIMD4(repeating: .nan) }, to: stage.output)])
        let step = submitted
        let source = stage.photograph(at: step)
        pending = try await submit()
        _ = try await finish()
        let (picture, reference) = try await (stage.renderer.reading(stage.output), stage.renderer.reading(source))
        let complete = picture.width == reference.width && picture.height == reference.height && picture.isFinite && reference.isFinite
        let (base, edges) = complete ? (reference.light, reference.detail) : (.nan, .nan)
        let valid = base.isFinite && edges.isFinite && base != 0 && edges != 0
        let (light, detail, changed) = valid ? (picture.light / base, picture.detail / edges, picture.changed(from: reference)) : (.nan, .nan, .nan)
        let ranges = workload.ranges
        let isShown = ranges.light ~= light && ranges.detail ~= detail && ranges.changed ~= changed
        let matches = isShown ? try await workload.answer?(stage, picture, step) ?? true : false
        return if matches { true } else { throw Fault.wrongPicture(workload.operation, workload.regime, step: step, light: light, detail: detail, changed: changed) }
    }

    // --- [CLEANUP]

    func close() async throws(RenderingError) {
        let frame = pending.take()
        _ = try await withTaskCancellationShield { () async throws(RenderingError) in try await frame?.ticket.completion() }
    }
}
