internal import BenchmarkSupport
internal import Effects
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

struct Workload: Sendable {
    fileprivate let operation: String
    fileprivate let regime: String
    fileprivate let prepare: @Sendable (Stage) async throws(any Error) -> @Sendable (_ step: Int) throws(RenderingError) -> [Pass]
    private var costs: Set<BenchmarkSupport.Measurement> = [.timed]
    fileprivate var size = Stage.fullHD
    fileprivate var subject = Stage.Subject.photograph
    fileprivate var timesPasses = false
    fileprivate var ranges: (light: ClosedRange<Double>, detail: ClosedRange<Double>, changed: ClosedRange<Double>) = (0.9...1.1, 0.5...2, 0.5...1)
}

extension Workload {
    init(
        passes operation: Any.Type, _ regime: String, timingPasses: Bool = false,
        _ prepare: @escaping @Sendable (Stage) async throws(any Error) -> @Sendable (_ step: Int) throws(RenderingError) -> [Pass]
    ) { self.init(operation: String(describing: operation), regime: regime, prepare: prepare, timesPasses: timingPasses) }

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

    // --- [CLAIMS]

    func shows(
        _ subject: Stage.Subject? = nil, size: SIMD2<Int>? = nil, moving costs: Set<BenchmarkSupport.Measurement>? = nil, light: ClosedRange<Double>? = nil, detail: ClosedRange<Double>? = nil,
        changed: ClosedRange<Double>? = nil
    ) -> Self {
        Self(
            operation: operation, regime: regime, prepare: prepare, costs: costs ?? self.costs, size: size ?? self.size, subject: subject ?? self.subject, timesPasses: timesPasses,
            ranges: (light ?? ranges.light, detail ?? ranges.detail, changed ?? ranges.changed))
    }

    func register() {
        BenchmarkCase<Frames, Frames.Cost>(
            operation, regime, size.x * size.y, "pixels", moves: costs, timedBy: [.init("gpu_ns", \.gpuNs), .init("gpu_peak_bytes", \.peakBytes), .init("gpu_allocated_bytes", \.allocatedBytes)]
        ) { _ in
            try await Frames(of: self)
        } run: { frames in
            try await frames.next()
        } check: { frames, _ in
            try await frames.check()
        }.register()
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
        case untimed(GPUCommitMetrics, after: Double)
        case wrongPicture(light: Double, detail: Double, changed: Double)
    }

    private let workload: Workload
    private let stage: Stage
    private let passes: @Sendable (_ step: Int) throws(RenderingError) -> [Pass]
    private let ring: FrameRing
    private let turns: any MTLEvent
    private let supplied: Int
    private var submitted = 0
    private var waiting: GPUSubmission?
    private var ended: Double = 0
    private var peak = 0
    private var settled = 0

    init(of workload: Workload) async throws(any Error) {
        self.workload = workload
        stage = try await Stage(workload.size, showing: workload.subject)
        passes = try await workload.prepare(stage)
        ring = try FrameRing(device: stage.device, label: workload.operation)
        turns =
            switch stage.device.makeEvent() {
            case let event?: event
            case nil: throw RenderingError.unavailable(.device)
            }
        supplied = stage.device.currentAllocatedSize
        settled = try await settledAllocation(samples: 8, retries: 64)
    }

    // --- [FRAMES]

    private func settledAllocation(samples: Int, retries: Int) async throws(any Error) -> Int {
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

    private func submit() async throws(RenderingError) -> GPUSubmission {
        ring.commandQueue.waitForEvent(turns, value: UInt64(submitted))
        let frame = try await stage.renderer.submit(passes(submitted), on: ring, bundle: EffectLibrary.bundle, measurePasses: workload.timesPasses)
        submitted += 1
        ring.commandQueue.signalEvent(turns, value: UInt64(submitted))
        return frame
    }

    func next() async throws(any Error) -> Cost {
        let frame =
            switch waiting {
            case let frame?: frame
            case nil: try await submit()
            }
        waiting = try await submit()
        let metrics = try await frame.completion()
        let before = exchange(&ended, with: metrics.gpuEndTime)
        let held = stage.device.currentAllocatedSize
        peak = max(peak, held - supplied)
        return switch Int((metrics.gpuTime * 1e9).rounded()) {
        case let nanoseconds where nanoseconds > 0 && metrics.gpuStartTime >= before: Cost(gpuNs: nanoseconds, peakBytes: peak, allocatedBytes: max(0, held - settled))
        default: throw Fault.untimed(metrics, after: before)
        }
    }

    // --- [ANSWER]

    func check() async throws(any Error) -> Bool {
        _ = try await waiting?.completion()
        _ = try await stage.renderer.run([.copy(from: stage.picture(.rgba16) { _ in SIMD4(repeating: .nan) }, to: stage.output)])
        let source = stage.photograph(at: submitted)
        _ = try await submit().completion()
        let (picture, reference) = try await (stage.renderer.reading(stage.output), stage.renderer.reading(source))
        let (light, detail, changed) = (picture.light / reference.light, picture.detail / reference.detail, picture.changed(from: reference))
        let ranges = workload.ranges
        return switch ranges.light ~= light && ranges.detail ~= detail && ranges.changed ~= changed {
        case true: true
        case false: throw Fault.wrongPicture(light: light, detail: detail, changed: changed)
        }
    }
}
