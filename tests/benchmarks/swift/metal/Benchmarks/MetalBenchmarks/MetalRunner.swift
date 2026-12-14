internal import Benchmark
internal import BenchmarkSupport
internal import Effects
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering

// --- [CONSTANTS] -----------------------------------------------------------------------

internal enum MetalMetrics {
    internal static let gpuNs = BenchmarkMetric.custom("gpu_ns", useScalingFactor: false)
    internal static let encodeNs = BenchmarkMetric.custom("encode_ns", useScalingFactor: false)
    internal static let cpuWaitNs = BenchmarkMetric.custom("cpu_wait_ns", useScalingFactor: false)
    internal static let gpuStallNs = BenchmarkMetric.custom("gpu_stall_ns", useScalingFactor: false)
    internal static let bytesPerSecond = BenchmarkMetric.custom("bytes_per_second", useScalingFactor: false)
    internal static let mpixPerSec = BenchmarkMetric.custom("mpix_per_sec", useScalingFactor: false)
    internal static let resourceBytes = BenchmarkMetric.custom("resource_bytes", useScalingFactor: false)
    internal static let gpuAllocatedBytes = BenchmarkMetric.custom("gpu_allocated_bytes", useScalingFactor: false)
    internal static let residencyNs = BenchmarkMetric.custom("residency_ns", useScalingFactor: false)
    internal static let residencyBytes = BenchmarkMetric.custom("residency_bytes", useScalingFactor: false)
    internal static let heapBytes = BenchmarkMetric.custom("heap_bytes", useScalingFactor: false)
    internal static let heapUsedBytes = BenchmarkMetric.custom("heap_used_bytes", useScalingFactor: false)
    internal static let maxThreads = BenchmarkMetric.custom("max_threads_per_threadgroup", useScalingFactor: false)
    internal static let simdWidth = BenchmarkMetric.custom("simd_width", useScalingFactor: false)
    internal static let occupancyBps = BenchmarkMetric.custom("occupancy_bps", useScalingFactor: false)
    internal static let threadgroupBytes = BenchmarkMetric.custom("threadgroup_bytes", useScalingFactor: false)
    internal static let tileBytes = BenchmarkMetric.custom("tile_bytes", useScalingFactor: false)
    internal static let binaryBytes = BenchmarkMetric.custom("pipeline_binary_bytes", useScalingFactor: false)
    internal static let codeBytes = BenchmarkMetric.custom("pipeline_code_bytes", useScalingFactor: false)
    internal static let archiveBytes = BenchmarkMetric.custom("pipeline_archive_bytes", useScalingFactor: false)
    internal static let airInstructions = BenchmarkMetric.custom("pipeline_air_instructions", useScalingFactor: false)
    internal static let aluInstructions = BenchmarkMetric.custom("pipeline_alu_instructions", useScalingFactor: false)
    internal static let textureInstructions = BenchmarkMetric.custom("pipeline_texture_instructions", useScalingFactor: false)
    internal static let memoryInstructions = BenchmarkMetric.custom("pipeline_memory_instructions", useScalingFactor: false)
    internal static let sampleBufferGpuNs = BenchmarkMetric.custom("sample_buffer_gpu_ns", useScalingFactor: false)
    internal static let compileColdNs = BenchmarkMetric.custom("compile_cold_ns", useScalingFactor: false)
    internal static let compileArchiveNs = BenchmarkMetric.custom("compile_archive_ns", useScalingFactor: false)
    internal static let compileBinaryArchiveNs = BenchmarkMetric.custom("compile_binary_archive_ns", useScalingFactor: false)
    internal static let compileCachedNs = BenchmarkMetric.custom("compile_cached_ns", useScalingFactor: false)
    internal static let stitchableCompileNs = BenchmarkMetric.custom("stitchable_compile_ns", useScalingFactor: false)

    internal static let workloadMetrics: [BenchmarkMetric] = [
        gpuNs, encodeNs, cpuWaitNs, gpuStallNs, bytesPerSecond, mpixPerSec, resourceBytes, gpuAllocatedBytes, residencyNs, residencyBytes, maxThreads, simdWidth, occupancyBps, threadgroupBytes,
        tileBytes, binaryBytes, codeBytes, archiveBytes, airInstructions, aluInstructions, textureInstructions, memoryInstructions
    ]

    internal static func passNs(_ label: String) -> BenchmarkMetric { .custom("pass_\(label)_ns", useScalingFactor: false) }

    internal static func stageNs(_ label: String) -> BenchmarkMetric { .custom("stage_\(label)_ns", useScalingFactor: false) }
}

// --- [MODELS] --------------------------------------------------------------------------

internal struct WorkloadDescriptor: Sendable {
    internal let label: String
    internal let pixels: Int
    internal let bytesPerFrame: Int
    internal let resourceBytes: Int
    internal let inspectedFunction: String?
    internal let inspectedBundle: Bundle
    internal let requireDistinctFrames: Bool
    internal let outputTexture: any MTLTexture
    internal let trackedAllocations: [any MTLAllocation]
    internal let encode: @Sendable (Int, inout PassGraph) throws(RenderingError) -> Void

    internal init(
        label: String, pixels: Int, bytesPerFrame: Int, resourceBytes: Int, inspectedFunction: String?, outputTexture: any MTLTexture, inspectedBundle: Bundle = EffectLibrary.bundle,
        requireDistinctFrames: Bool = true, trackedAllocations: [any MTLAllocation] = [], encode: @escaping @Sendable (Int, inout PassGraph) throws(RenderingError) -> Void
    ) {
        self.label = label
        self.pixels = pixels
        self.bytesPerFrame = bytesPerFrame
        self.resourceBytes = resourceBytes
        self.inspectedFunction = inspectedFunction
        self.inspectedBundle = inspectedBundle
        self.requireDistinctFrames = requireDistinctFrames
        self.outputTexture = outputTexture
        self.trackedAllocations = trackedAllocations
        self.encode = encode
    }
}

private struct InFlightEntry: Sendable {
    let submission: GPUSubmission
    let frameIndex: Int
    let encodeNs: Int
}

private struct DigestResult: Sendable {
    let digest: UInt64
    let allFinite: Bool
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal func elapsedNanoseconds(_ duration: Duration) -> Int {
    let parts = duration.components
    return max(0, Int(parts.seconds) * 1_000_000_000 + Int(parts.attoseconds / 1_000_000_000))
}

internal func textureDigest(device: any MTLDevice, texture: any MTLTexture) throws(RenderingError) -> UInt64 {
    let result = try readbackDigest(device: device, texture: texture)
    return switch result.allFinite {
    case true: result.digest
    case false: throw RenderingError(.unavailable(.commandBuffer(0)))
    }
}

private func fnv1aHash(_ bytes: UnsafeRawBufferPointer) -> UInt64 {
    let offsetBasis: UInt64 = 14_695_981_039_346_656_037
    let prime: UInt64 = 1_099_511_628_211
    return bytes.reduce(offsetBasis) { hash, byte in (hash ^ UInt64(byte)) &* prime }
}

private func pixelBytesPerTexel(_ format: MTLPixelFormat) -> Int {
    switch format {
    case .r8Unorm, .r8Uint: 1
    case .r16Float, .r16Unorm, .r16Uint, .rg8Unorm: 2
    case .r32Float, .r32Uint, .rg16Float, .rgba8Unorm, .rgba8Unorm_srgb, .bgra8Unorm, .bgra8Unorm_srgb, .rgb10a2Unorm, .bgr10a2Unorm, .depth32Float: 4
    case .rg32Float, .rgba16Float, .rgba16Unorm: 8
    case .rgba32Float: 16
    default: 8
    }
}

private func isAllFinite(_ bytes: UnsafeRawBufferPointer, format: MTLPixelFormat) -> Bool {
    switch format {
    case .rgba32Float, .rg32Float, .r32Float, .depth32Float:
        let count = bytes.count / MemoryLayout<Float>.stride
        return (0..<count).allSatisfy { index in unsafe bytes.loadUnaligned(fromByteOffset: index * MemoryLayout<Float>.stride, as: Float.self).isFinite }
    case .rgba16Float, .rg16Float, .r16Float:
        let count = bytes.count / MemoryLayout<Float16>.stride
        return (0..<count).allSatisfy { index in unsafe bytes.loadUnaligned(fromByteOffset: index * MemoryLayout<Float16>.stride, as: Float16.self).isFinite }
    default: true
    }
}

private func readbackDigest(device: any MTLDevice, texture: any MTLTexture) throws(RenderingError) -> DigestResult {
    let sampleW = min(texture.width, 64)
    let sampleH = min(texture.height, 64)
    let bpp = pixelBytesPerTexel(texture.pixelFormat)
    let rowBytes = sampleW * bpp
    let totalBytes = max(16, rowBytes * sampleH)
    let staging =
        switch device.makeBuffer(length: totalBytes, options: .storageModeShared) {
        case let buffer?: buffer
        case nil: throw RenderingError(.unavailable(.commandBuffer(0)))
        }
    let queue =
        switch device.makeCommandQueue() {
        case let made?: made
        case nil: throw RenderingError(.unavailable(.commandBuffer(0)))
        }
    let cmd =
        switch queue.makeCommandBuffer() {
        case let made?: made
        case nil: throw RenderingError(.unavailable(.commandBuffer(0)))
        }
    let blit =
        switch cmd.makeBlitCommandEncoder() {
        case let made?: made
        case nil: throw RenderingError(.unavailable(.commandBuffer(0)))
        }
    blit.copy(
        from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: MTLSize(width: sampleW, height: sampleH, depth: 1), to: staging, destinationOffset: 0,
        destinationBytesPerRow: rowBytes, destinationBytesPerImage: totalBytes)
    blit.endEncoding()
    cmd.commit()
    cmd.waitUntilCompleted()
    let raw = unsafe UnsafeRawBufferPointer(start: staging.contents(), count: rowBytes * sampleH)
    let finite = unsafe isAllFinite(raw, format: texture.pixelFormat)
    let digest = unsafe fnv1aHash(raw)
    return DigestResult(digest: digest, allFinite: finite && cmd.status == .completed)
}

private func commitResidency(device: any MTLDevice, queue: any MTL4CommandQueue, allocations: [any MTLAllocation]) -> (set: (any MTLResidencySet)?, ns: Int, bytes: Int) {
    let descriptor = MTLResidencySetDescriptor()
    descriptor.initialCapacity = max(1, allocations.count)
    return switch try? device.makeResidencySet(descriptor: descriptor) {
    case let set?:
        {
            allocations.forEach { allocation in set.addAllocation(allocation) }
            let start = ContinuousClock.now
            set.commit()
            set.requestResidency()
            queue.addResidencySet(set)
            let elapsed = elapsedNanoseconds(ContinuousClock.now - start)
            return (set, elapsed, set.allocatedSize)
        }()
    case nil: (nil, 0, 0)
    }
}

private func settleWarmup(ring: FrameRing, descriptor: WorkloadDescriptor) async throws(RenderingError) {
    let windowSize = 4
    let maxRounds = 12
    func sampleWindow(frameStart: Int) async throws(RenderingError) -> (median: Double, nextFrame: Int) {
        func step(remaining: Int, frame: Int, collected: [Double]) async throws(RenderingError) -> (values: [Double], nextFrame: Int) {
            switch remaining {
            case 0: (collected, frame)
            default:
                let submission = try await ring.submit(label: descriptor.label) { graph throws(RenderingError) in try descriptor.encode(frame % 2, &graph) }
                let metrics = try await ring.awaitCompletion(submission)
                let gpu = max(1e-9, metrics.gpuEndTime - metrics.gpuStartTime)
                return try await step(remaining: remaining - 1, frame: frame + 1, collected: collected + [gpu])
            }
        }
        let result = try await step(remaining: windowSize, frame: frameStart, collected: [])
        let sorted = result.values.sorted()
        return (sorted[sorted.count / 2], result.nextFrame)
    }
    func converge(round: Int, previousMedian: Double, frame: Int) async throws(RenderingError) {
        let current = try await sampleWindow(frameStart: frame)
        let ratio = abs(current.median - previousMedian) / max(previousMedian, current.median, 1e-9)
        let _: Void =
            switch round >= maxRounds || ratio <= 0.05 {
            case true: ()
            case false: try await converge(round: round + 1, previousMedian: current.median, frame: current.nextFrame)
            }
    }
    let first = try await sampleWindow(frameStart: 0)
    try await converge(round: 1, previousMedian: first.median, frame: first.nextFrame)
}

// --- [SERVICES] ------------------------------------------------------------------------

internal actor PipelinedSession {
    private let ring: FrameRing
    private let descriptor: WorkloadDescriptor
    private let stats: PipelineStats
    private let residencySet: (any MTLResidencySet)?
    private let residencyNs: Int
    private let residencyBytes: Int
    private let expectedDigests: [UInt64]
    private let baselineAllocatedBytes: Int
    private var inflight: InFlightEntry?
    private var nextFrame: Int
    private var previousGpuEnd: CFTimeInterval

    private init(
        ring: FrameRing, descriptor: WorkloadDescriptor, stats: PipelineStats, residencySet: (any MTLResidencySet)?, residencyNs: Int, residencyBytes: Int, expectedDigests: [UInt64],
        baselineAllocatedBytes: Int, inflight: InFlightEntry?
    ) {
        self.ring = ring
        self.descriptor = descriptor
        self.stats = stats
        self.residencySet = residencySet
        self.residencyNs = residencyNs
        self.residencyBytes = residencyBytes
        self.expectedDigests = expectedDigests
        self.baselineAllocatedBytes = baselineAllocatedBytes
        self.inflight = inflight
        self.nextFrame = inflight == nil ? 0 : 1
        self.previousGpuEnd = 0
    }

    internal static func open(descriptor: WorkloadDescriptor) async throws(RenderingError) -> PipelinedSession {
        let renderer = try Renderer.shared
        let ring = try FrameRing(device: renderer.device, depth: .triple, label: "MetalBench.\(descriptor.label)")
        let tracked = descriptor.trackedAllocations.isEmpty ? [descriptor.outputTexture as any MTLAllocation] : descriptor.trackedAllocations
        let residency = commitResidency(device: renderer.device, queue: ring.commandQueue, allocations: tracked)

        let digest0 = try await runAndDigest(ring: ring, descriptor: descriptor, frame: 0)
        let digest1 = try await runAndDigest(ring: ring, descriptor: descriptor, frame: 1)
        switch !descriptor.requireDistinctFrames || digest0 != digest1 {
        case true: ()
        case false: throw RenderingError(.unavailable(.commandBuffer(1)))
        }

        let stats =
            switch descriptor.inspectedFunction {
            case let fn?: await PipelineInspector.shared.inspectCompute(device: renderer.device, bundle: descriptor.inspectedBundle, functionName: fn)
            case nil: PipelineStats.empty
            }

        let primed: InFlightEntry? =
            switch Measurement.current {
            case .smoke: nil
            case .timed, .counted, .instructions:
                try await { () async throws(RenderingError) in
                    try await settleWarmup(ring: ring, descriptor: descriptor)
                    let encStart = ContinuousClock.now
                    let sub = try await ring.submit(label: descriptor.label) { graph throws(RenderingError) in try descriptor.encode(0, &graph) }
                    return InFlightEntry(submission: sub, frameIndex: 0, encodeNs: elapsedNanoseconds(ContinuousClock.now - encStart))
                }()
            }
        return PipelinedSession(
            ring: ring, descriptor: descriptor, stats: stats, residencySet: residency.set, residencyNs: residency.ns, residencyBytes: residency.bytes, expectedDigests: [digest0, digest1],
            baselineAllocatedBytes: renderer.device.currentAllocatedSize, inflight: primed)
    }

    private static func runAndDigest(ring: FrameRing, descriptor: WorkloadDescriptor, frame: Int) async throws(RenderingError) -> UInt64 {
        let sub = try await ring.submit(label: descriptor.label) { graph throws(RenderingError) in try descriptor.encode(frame, &graph) }
        let metrics = try await ring.awaitCompletion(sub)
        switch metrics.error {
        case nil: return try textureDigest(device: ring.device, texture: descriptor.outputTexture)
        case let err?: throw RenderingError(.commandBufferFailed(err))
        }
    }

    internal func step(benchmark: Benchmark) async throws(RenderingError) {
        switch inflight {
        case let prior?:
            let frameToSubmit = nextFrame % 2
            nextFrame += 1
            let encStart = ContinuousClock.now
            let nextSub = try await ring.submit(label: descriptor.label) { graph throws(RenderingError) in try descriptor.encode(frameToSubmit, &graph) }
            let nextEncodeNs = elapsedNanoseconds(ContinuousClock.now - encStart)
            let waitStart = ContinuousClock.now
            let metrics = try await ring.awaitCompletion(prior.submission)
            let waitNs = elapsedNanoseconds(ContinuousClock.now - waitStart)
            benchmark.stopMeasurement()
            recordMetrics(metrics: metrics, encodeNs: prior.encodeNs, waitNs: waitNs, benchmark: benchmark)
            inflight = InFlightEntry(submission: nextSub, frameIndex: frameToSubmit, encodeNs: nextEncodeNs)
        case nil:
            let encStart = ContinuousClock.now
            let sub = try await ring.submit(label: descriptor.label) { graph throws(RenderingError) in try descriptor.encode(0, &graph) }
            let encNs = elapsedNanoseconds(ContinuousClock.now - encStart)
            let waitStart = ContinuousClock.now
            let metrics = try await ring.awaitCompletion(sub)
            let waitNs = elapsedNanoseconds(ContinuousClock.now - waitStart)
            benchmark.stopMeasurement()
            recordMetrics(metrics: metrics, encodeNs: encNs, waitNs: waitNs, benchmark: benchmark)
            let actual = try textureDigest(device: ring.device, texture: descriptor.outputTexture)
            switch actual == expectedDigests[0] {
            case true: ()
            case false: benchmark.error("Metal output digest diverged from expected frame")
            }
        }
    }

    internal func finish() async throws(RenderingError) {
        let releaseResidency: () -> Void = {
            switch self.residencySet {
            case let set?:
                self.ring.commandQueue.removeResidencySet(set)
                set.endResidency()
            case nil: ()
            }
        }
        switch inflight {
        case let tail?:
            inflight = nil
            let metrics = try await ring.awaitCompletion(tail.submission)
            let actual = try textureDigest(device: ring.device, texture: descriptor.outputTexture)
            releaseResidency()
            switch (metrics.error, actual == expectedDigests[tail.frameIndex]) {
            case (nil, true): ()
            case (let err?, _): throw RenderingError(.commandBufferFailed(err))
            case (nil, false): throw RenderingError(.unavailable(.commandBuffer(2)))
            }
        case nil: releaseResidency()
        }
    }

    private func recordMetrics(metrics: GPUCommitMetrics, encodeNs: Int, waitNs: Int, benchmark: Benchmark) {
        let durationSec = metrics.gpuEndTime - metrics.gpuStartTime
        let gpuNs = metrics.gpuStartTime > 0 && durationSec > 0 ? Int((durationSec * 1e9).rounded()) : 0
        let stallNs = previousGpuEnd > 0 && metrics.gpuStartTime > previousGpuEnd ? Int(((metrics.gpuStartTime - previousGpuEnd) * 1e9).rounded()) : 0
        previousGpuEnd = max(previousGpuEnd, metrics.gpuEndTime)
        let bytesPerSec = durationSec > 0 ? Int((Double(descriptor.bytesPerFrame) / durationSec).rounded()) : 0
        let mpixPerSec = durationSec > 0 ? Int((Double(descriptor.pixels) / (durationSec * 1e6)).rounded()) : 0
        let allocDelta = max(0, ring.device.currentAllocatedSize - baselineAllocatedBytes)

        switch gpuNs > 0 && metrics.error == nil {
        case true:
            benchmark.measurement(MetalMetrics.gpuNs, gpuNs)
            benchmark.measurement(MetalMetrics.encodeNs, encodeNs)
            benchmark.measurement(MetalMetrics.cpuWaitNs, waitNs)
            benchmark.measurement(MetalMetrics.gpuStallNs, stallNs)
            benchmark.measurement(MetalMetrics.bytesPerSecond, bytesPerSec)
            benchmark.measurement(MetalMetrics.mpixPerSec, mpixPerSec)
            benchmark.measurement(MetalMetrics.resourceBytes, descriptor.resourceBytes)
            benchmark.measurement(MetalMetrics.gpuAllocatedBytes, allocDelta)
            benchmark.measurement(MetalMetrics.residencyNs, residencyNs)
            benchmark.measurement(MetalMetrics.residencyBytes, residencyBytes)
            benchmark.measurement(MetalMetrics.maxThreads, stats.maxThreadsPerThreadgroup)
            benchmark.measurement(MetalMetrics.simdWidth, stats.simdWidth)
            benchmark.measurement(MetalMetrics.occupancyBps, stats.occupancyBps)
            benchmark.measurement(MetalMetrics.threadgroupBytes, stats.threadgroupBytes)
            benchmark.measurement(MetalMetrics.tileBytes, stats.tileBytes)
            benchmark.measurement(MetalMetrics.binaryBytes, stats.binaryBytes)
            benchmark.measurement(MetalMetrics.codeBytes, stats.codeBytes)
            benchmark.measurement(MetalMetrics.archiveBytes, stats.archiveBytes)
            benchmark.measurement(MetalMetrics.airInstructions, stats.air.total)
            benchmark.measurement(MetalMetrics.aluInstructions, stats.air.alu)
            benchmark.measurement(MetalMetrics.textureInstructions, stats.air.texture)
            benchmark.measurement(MetalMetrics.memoryInstructions, stats.air.memory)
        case false: benchmark.error("Metal command produced no valid GPU timestamp interval")
        }
    }
}

private actor SessionBox {
    private var active: PipelinedSession?

    func store(_ session: PipelinedSession) -> PipelinedSession {
        active = session
        return session
    }

    func finish() async throws(RenderingError) {
        let session = active
        active = nil
        switch session {
        case let held?: try await held.finish()
        case nil: ()
        }
    }
}

internal func registerMetalWorkload(_ name: String, tags: [String: String], build: @escaping @Sendable () async throws(RenderingError) -> WorkloadDescriptor) {
    let measurement = Measurement.current
    let box = SessionBox()
    Benchmark(name, configuration: measurement.configuration(tags: tags, timing: MetalMetrics.workloadMetrics)) { (benchmark: Benchmark, session: PipelinedSession) in
        try await session.step(benchmark: benchmark)
    } setup: { () async throws(RenderingError) in
        let session = try await PipelinedSession.open(descriptor: try await build())
        return await box.store(session)
    } teardown: {
        try await box.finish()
    }
}
