internal import BenchmarkSupport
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
    var size = SIMD2(1_920, 1_080)
    var subject = Subject.photograph
    var timesPasses = false
    fileprivate var ranges: (light: ClosedRange<Double>, detail: ClosedRange<Double>, changed: ClosedRange<Double>) = (0.9...1.1, 0.5...2, 0.5...1)
}

extension Workload {
    static func passes(
        _ operation: String, _ regime: String, _ prepare: @escaping @Sendable (Stage) async throws(any Error) -> @Sendable (_ step: Int) throws(RenderingError) -> [Pass]
    ) -> Self { Self(operation: operation, regime: regime, prepare: prepare) }

    init(
        _ operation: String, _ regime: String, draw prepare: @escaping @Sendable (Stage) async throws(any Error) -> @Sendable (_ step: Int, _ graph: inout PassGraph) throws(RenderingError) -> Void
    ) {
        self.init(
            operation: operation, regime: regime,
            prepare: { stage in
                let draw = try await prepare(stage)
                return { step in [.recorded(operation) { graph throws(RenderingError) in try draw(step, &graph) }] }
            })
    }

    init<Drawn: ComputeEffect>(_ regime: String, from start: Double = 0, effect: @escaping @Sendable (Stage) async throws(any Error) -> Drawn) {
        self.init(drawing: regime, from: start) { stage in (try await effect(stage), nil) }
    }

    init<Drawn: ComputeEffect>(
        _ effect: Drawn, _ regime: String, from start: Double = 0, reading picture: @escaping @Sendable (Stage) async throws(any Error) -> (any MTLTexture)? = { _ in nil }
    ) { self.init(drawing: regime, from: start) { stage in (effect, try await picture(stage)) } }

    private init<Drawn: ComputeEffect>(
        drawing regime: String, from start: Double, _ make: @escaping @Sendable (Stage) async throws(any Error) -> (effect: Drawn, picture: (any MTLTexture)?)
    ) {
        self.init(String(describing: Drawn.self), regime) { stage in
            let (effect, picture) = try await make(stage)
            let (session, frame) = (ComputeEffectSession(device: stage.device), EffectFrame(covering: stage.output))
            return { step, graph throws(RenderingError) in
                let textures = EffectTextures(source: stage.photographs[step % 2], picture: picture, destination: stage.output, session: session)
                try graph.encode(effect, textures, in: frame.at(start + Double(step) / 60))
            }
        }
    }

    // --- [CLAIMS]

    func shows(light: ClosedRange<Double> = 0.9...1.1, detail: ClosedRange<Double> = 0.5...2, changed: ClosedRange<Double> = 0.5...1) -> Self {
        with { workload in workload.ranges = (light, detail, changed) }
    }

    fileprivate func judge(_ picture: Raster<SIMD4<Float16>>, of source: Raster<SIMD4<Float16>>) throws(WrongPicture) -> Bool {
        let found = WrongPicture(light: picture.light / source.light, detail: picture.detail / source.detail, changed: picture.changed(from: source))
        return switch ranges.light ~= found.light && ranges.detail ~= found.detail && ranges.changed ~= found.changed {
        case true: true
        case false: throw found
        }
    }

    func register() {
        BenchmarkCase<Frames, Frames.Cost>(
            operation, regime, size.x * size.y, "pixels", moves: costs,
            timedBy: [.init("gpu_ns", \.gpuNs), .init("gpu_peak_bytes", \.peakBytes), .init("gpu_allocated_bytes", \.allocatedBytes)]
        ) { _ in
            try await Frames(of: self)
        } run: { frames in
            try await frames.next()
        } check: { frames, _ in
            try await frames.check()
        }.register()
    }
}

private struct WrongPicture: Error {
    let light: Double
    let detail: Double
    let changed: Double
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
        let source = stage.photographs[submitted % 2]
        _ = try await submit().completion()
        return try await workload.judge(stage.renderer.reading(stage.output), of: stage.renderer.reading(source))
    }
}
