internal import Benchmark
internal import BenchmarkSupport
internal import Effects
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import Synchronization

// --- [CONSTANTS] -----------------------------------------------------------------------

internal enum MetalMetrics {
    internal static let gpuNs = BenchmarkMetric.custom("gpu_ns", useScalingFactor: false)
    internal static let encodeNs = BenchmarkMetric.custom("encode_ns", useScalingFactor: false)
    internal static let gpuAllocatedBytes = BenchmarkMetric.custom("gpu_allocated_bytes", useScalingFactor: false)

    internal static func passNs(_ label: String) -> BenchmarkMetric { .custom("pass_\(label)_ns", useScalingFactor: false) }
}

// --- [ERRORS] --------------------------------------------------------------------------

internal enum WorkloadFailure: Error {
    case framesAlike(String)
    case frameChanged(String)
    case pixelsInvalid(String)
    case intervalMissing(String)
}

// --- [MODELS] --------------------------------------------------------------------------

internal struct WorkloadDescriptor: Sendable {
    internal let label: String
    internal let outputTexture: any MTLTexture
    internal var evolves = false
    internal let trackedAllocations: [any MTLAllocation]
    internal let encode: @Sendable (Int, inout PassGraph) throws(RenderingError) -> Void
}

private struct Submitted: Sendable {
    let submission: GPUSubmission
    let frame: Int
    let encodeNs: Int
}

private struct Sample: Sendable {
    let gpuNs: Int
    let encodeNs: Int
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal func elapsedNanoseconds(_ duration: Duration) -> Int { Int(duration / .nanoseconds(1)) }

private func digest(of texture: any MTLTexture, for workload: WorkloadDescriptor, on renderer: Renderer) async throws(any Error) -> Int {
    let copy = try makeTexture(device: renderer.device, width: texture.width, height: texture.height, pixelFormat: .rgba32Float)
    _ = try await renderer.run([Pass("field_copy", bindings: [.texture(0): .texture(copy), .texture(1): .texture(texture)])], bundle: EffectLibrary.bundle)
    let pixels = unsafe [SIMD4<Float>](unsafeUninitializedCapacity: copy.width * copy.height) { storage, count in
        unsafe storage.baseAddress.map { start in
            unsafe copy.getBytes(start, bytesPerRow: copy.width * MemoryLayout<SIMD4<Float>>.stride, from: MTLRegionMake2D(0, 0, copy.width, copy.height), mipmapLevel: 0)
        }
        count = storage.count
    }
    let finite = pixels.allSatisfy { pixel in pixel.x.isFinite && pixel.y.isFinite && pixel.z.isFinite && pixel.w.isFinite }
    return switch finite && pixels.contains(where: { pixel in pixel != pixels[0] }) {
    case true: pixels.hashValue
    case false: throw WorkloadFailure.pixelsInvalid(workload.label)
    }
}

private func requestedResidency(_ allocations: [any MTLAllocation], on queue: any MTL4CommandQueue) throws(any Error) -> any MTLResidencySet {
    let descriptor = MTLResidencySetDescriptor()
    descriptor.initialCapacity = allocations.count
    let set = try queue.device.makeResidencySet(descriptor: descriptor)
    set.addAllocations(allocations)
    set.commit()
    set.requestResidency()
    queue.addResidencySet(set)
    return set
}

extension FrameRing {
    fileprivate func submitted(_ workload: WorkloadDescriptor, frame: Int) async throws(RenderingError) -> Submitted {
        let start = ContinuousClock.now
        let submission = try await submit(label: workload.label) { graph throws(RenderingError) in try workload.encode(frame, &graph) }
        return Submitted(submission: submission, frame: frame, encodeNs: elapsedNanoseconds(ContinuousClock.now - start))
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal actor PipelinedSession {
    private let workload: WorkloadDescriptor
    private let renderer: Renderer
    private let ring: FrameRing
    private let residency: any MTLResidencySet
    private let digests: [Int]
    private var inFlight: Submitted
    private var gpuEnd: CFTimeInterval = 0
    private var allocatedBytes: Int

    private init(workload: WorkloadDescriptor, renderer: Renderer, ring: FrameRing, residency: any MTLResidencySet, digests: [Int], inFlight: Submitted) {
        self.workload = workload
        self.renderer = renderer
        self.ring = ring
        self.residency = residency
        self.digests = digests
        self.inFlight = inFlight
        allocatedBytes = renderer.device.currentAllocatedSize
    }

    internal static func open(_ workload: WorkloadDescriptor) async throws(any Error) -> PipelinedSession {
        let renderer = try Renderer.shared
        let ring = try FrameRing(device: renderer.device, depth: .triple, label: "MetalBench.\(workload.label)")
        let residency = try requestedResidency(workload.trackedAllocations, on: ring.commandQueue)
        _ = try await ring.awaitCompletion(ring.submitted(workload, frame: 0).submission)
        let first = try await digest(of: workload.outputTexture, for: workload, on: renderer)
        _ = try await ring.awaitCompletion(ring.submitted(workload, frame: 1).submission)
        let second = try await digest(of: workload.outputTexture, for: workload, on: renderer)
        switch (workload.evolves, first == second) {
        case (false, true): throw WorkloadFailure.framesAlike(workload.label)
        case (true, _), (false, false): ()
        }
        let session = PipelinedSession(workload: workload, renderer: renderer, ring: ring, residency: residency, digests: [first, second], inFlight: try await ring.submitted(workload, frame: 0))
        switch Measurement.current {
        case .smoke: ()
        case .timed, .counted, .instructions: try await session.settle()
        }
        return session
    }

    internal func step(_ benchmark: Benchmark) async throws(any Error) {
        let sample = try await advance()
        benchmark.stopMeasurement()
        benchmark.measurement(MetalMetrics.gpuNs, sample.gpuNs)
        benchmark.measurement(MetalMetrics.encodeNs, sample.encodeNs)
        benchmark.measurement(MetalMetrics.gpuAllocatedBytes, max(0, renderer.device.currentAllocatedSize - allocatedBytes))
    }

    internal func finish() async throws(any Error) {
        _ = try await ring.awaitCompletion(inFlight.submission)
        let last = try await digest(of: workload.outputTexture, for: workload, on: renderer)
        ring.commandQueue.removeResidencySet(residency)
        residency.endResidency()
        switch workload.evolves || last == digests[inFlight.frame] {
        case true: ()
        case false: throw WorkloadFailure.frameChanged(workload.label)
        }
    }

    private func advance() async throws(any Error) -> Sample {
        let prior = inFlight
        inFlight = try await ring.submitted(workload, frame: 1 - prior.frame)
        let metrics = try await ring.awaitCompletion(prior.submission)
        let seconds = metrics.gpuEndTime - max(metrics.gpuStartTime, gpuEnd)
        gpuEnd = metrics.gpuEndTime
        return switch metrics.gpuStartTime > 0 && seconds > 0 {
        case true: Sample(gpuNs: Int((seconds * 1e9).rounded()), encodeNs: prior.encodeNs)
        case false: throw WorkloadFailure.intervalMissing(workload.label)
        }
    }

    private func settle() async throws(any Error) {
        try await settle(after: median(of: 8), rounds: 12)
        allocatedBytes = renderer.device.currentAllocatedSize
    }

    private func settle(after previous: Int, rounds: Int) async throws(any Error) {
        let current = try await median(of: 8)
        switch rounds == 0 || Double(abs(current - previous)) <= 0.05 * Double(max(current, previous)) {
        case true: ()
        case false: try await settle(after: current, rounds: rounds - 1)
        }
    }

    private func median(of remaining: Int, _ held: [Int] = []) async throws(any Error) -> Int {
        switch remaining {
        case 0: held.sorted()[held.count / 2]
        default: try await median(of: remaining - 1, held + [advance().gpuNs])
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerMetalWorkload(_ name: String, tags: [String: String], build: @escaping @Sendable () async throws(RenderingError) -> WorkloadDescriptor) {
    let opened = Mutex<PipelinedSession?>(nil)
    Benchmark(name, configuration: Measurement.current.configuration(tags: tags, timing: [MetalMetrics.gpuNs, MetalMetrics.encodeNs, MetalMetrics.gpuAllocatedBytes])) {
        (benchmark: Benchmark, session: PipelinedSession) in
        try await session.step(benchmark)
    } setup: {
        let session = try await PipelinedSession.open(build())
        opened.withLock { held in held = session }
        return session
    } teardown: {
        try await opened.withLock { held in held.take() }?.finish()
    }
}

internal func registerEffect(_ label: String, evolves: Bool = false, _ make: @escaping @Sendable (SharedSurfaces) throws(RenderingError) -> any ComputeEffect) {
    BenchScales.singleHD.forEach { width, height in
        registerMetalWorkload("ComputeEffect.encode", tags: ["effect": label, "resolution": "\(width)x\(height)"]) { () async throws(RenderingError) in
            let surfaces = try sharedSurfaces(width: width, height: height)
            let effect = try make(surfaces)
            let session = ComputeEffectSession(device: surfaces.device)
            return WorkloadDescriptor(label: label, outputTexture: surfaces.output, evolves: evolves, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                try effect.encode(
                    source: frame == 0 ? surfaces.naturalA : surfaces.naturalB, destination: surfaces.output, context: EffectContext(time: Double(frame) * 0.75 + 0.5), budget: .full, session: session,
                    into: &graph)
            }
        }
    }
}
