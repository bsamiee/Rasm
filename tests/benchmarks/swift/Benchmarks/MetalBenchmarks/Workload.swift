internal import BenchmarkSupport
internal import Containers
internal import Effects
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

struct Workload: Editable, Sendable {
    fileprivate let operation: String
    fileprivate let regime: String
    fileprivate let prepare: @Sendable (Stage) async throws(any Error) -> @Sendable (_ step: Int) throws(RenderingError) -> [Pass]
    var costs: Set<BenchmarkSupport.Measurement> = [.timed]
    var size = Stage.fullHD
    var subject = Stage.Subject.photograph
    var timesPasses = false
    fileprivate var ranges: (light: ClosedRange<Double>, detail: ClosedRange<Double>, changed: ClosedRange<Double>) = (0.9...1.1, 0.5...2, 0.5...1)
}

extension Workload {
    static func passes(_ operation: Any.Type, _ regime: String, _ prepare: @escaping @Sendable (Stage) async throws(any Error) -> @Sendable (_ step: Int) throws(RenderingError) -> [Pass]) -> Self {
        Self(operation: String(describing: operation), regime: regime, prepare: prepare)
    }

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

    func shows(light: ClosedRange<Double>? = nil, detail: ClosedRange<Double>? = nil, changed: ClosedRange<Double>? = nil) -> Self {
        with { workload in workload.ranges = (light ?? ranges.light, detail ?? ranges.detail, changed ?? ranges.changed) }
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
        try await settle(from: 0, windows: 64)
        settled = stage.device.currentAllocatedSize
    }

    // --- [FRAMES]

    private func settle(from before: Int, windows: Int) async throws(any Error) {
        let now = try await median(of: 8)
        switch windows {
        case _ where Double(abs(now - before)) <= 0.05 * Double(before): ()
        case 1...: try await settle(from: now, windows: windows - 1)
        default: throw Fault.unsettled
        }
    }

    private func median(of remaining: Int, _ times: [Int] = []) async throws(any Error) -> Int {
        switch remaining {
        case 0: times.sorted()[times.count / 2]
        default: try await median(of: remaining - 1, times + [next().gpuNs])
        }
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
