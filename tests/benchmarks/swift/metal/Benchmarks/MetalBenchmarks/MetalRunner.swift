internal import Benchmark
internal import BenchmarkSupport
internal import Effects
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import Synchronization

// --- [VALUES] --------------------------------------------------------------------------

internal enum MetalMetrics {
    internal static let gpuNs = BenchmarkMetric.custom("gpu_ns", useScalingFactor: false)
    internal static let encodeNs = BenchmarkMetric.custom("encode_ns", useScalingFactor: false)
    internal static let gpuAllocatedBytes = BenchmarkMetric.custom("gpu_allocated_bytes", useScalingFactor: false)
    internal static let gpuCreatedBytes = BenchmarkMetric.custom("gpu_created_bytes", useScalingFactor: false)
    internal static let gpuBytes = BenchmarkMetric.custom("gpu_bytes", useScalingFactor: false)
    internal static let gpuArgumentTables = BenchmarkMetric.custom("gpu_argument_tables", useScalingFactor: false)
    internal static let gpuPasses = BenchmarkMetric.custom("gpu_passes", useScalingFactor: false)
    internal static let archiveBytes = BenchmarkMetric.custom("pipeline_archive_bytes", useScalingFactor: false)
    internal static let libraryBytes = BenchmarkMetric.custom("library_bytes", useScalingFactor: false)

    internal static func passNs(_ label: String) -> BenchmarkMetric { .custom("pass_\(label)_ns", useScalingFactor: false) }
}

private let fnvOffsetBasis: UInt64 = 14_695_981_039_346_656_037
private let fnvPrime: UInt64 = 1_099_511_628_211

// --- [TYPES] ---------------------------------------------------------------------------

internal enum WorkloadOutput: Sendable {
    case texture(any MTLTexture)
    case buffer(any MTLBuffer)
}

internal struct WorkloadDescriptor: Sendable {
    internal let label: String
    internal let trackedAllocations: [any MTLAllocation]
    internal var evolves = false
    internal let encode: @Sendable (Int, inout PassGraph) throws(RenderingError) -> WorkloadOutput
}

extension WorkloadDescriptor {
    internal init(
        label: String, outputTexture: any MTLTexture, trackedAllocations: [any MTLAllocation], evolves: Bool = false, encode: @escaping @Sendable (Int, inout PassGraph) throws(RenderingError) -> Void
    ) {
        self.init(label: label, trackedAllocations: trackedAllocations, evolves: evolves) { frame, graph throws(RenderingError) in
            try encode(frame, &graph)
            return .texture(outputTexture)
        }
    }
}

internal enum WorkloadFailure: Error {
    case framesAlike(String)
    case frameChanged(String)
    case pixelsInvalid(String)
    case intervalMissing(String)
}

private struct Submitted: Sendable {
    let submission: GPUSubmission
    let frame: Int
    let output: WorkloadOutput
    let encodeNs: Int
    let allocations: [any MTLAllocation]
    let argumentTables: Int
}

private struct Sample: Sendable {
    let gpuNs: Int
    let encodeNs: Int
    let gpuBytes: Int
    let createdBytes: Int
    let argumentTables: Int
}

internal actor PipelinedSession {
    private let workload: WorkloadDescriptor
    private let renderer: Renderer
    private let ring: FrameRing
    private let residency: any MTLResidencySet
    private let digests: [UInt64]
    private var inFlight: Submitted
    private var known: [[any MTLAllocation]]
    private var gpuEnd: CFTimeInterval = 0
    private var allocatedBytes: Int

    private init(workload: WorkloadDescriptor, renderer: Renderer, ring: FrameRing, residency: any MTLResidencySet, digests: [UInt64], known: [[any MTLAllocation]], inFlight: Submitted) {
        self.workload = workload
        self.renderer = renderer
        self.ring = ring
        self.residency = residency
        self.digests = digests
        self.known = known
        self.inFlight = inFlight
        allocatedBytes = renderer.device.currentAllocatedSize
    }

    internal static func open(_ workload: WorkloadDescriptor) async throws(any Error) -> PipelinedSession {
        let renderer = try Renderer.shared
        let ring = try FrameRing(device: renderer.device, depth: .triple, label: "MetalBench.\(workload.label)")
        let residency = try requestedResidency(workload.trackedAllocations, on: ring.commandQueue)
        do {
            let first = try await ring.completed(workload, frame: 0)
            let firstDigest = try await digest(of: first.output, for: workload.label, on: renderer)
            let second = try await ring.completed(workload, frame: 1)
            let digests = try alternating(firstDigest, await digest(of: second.output, for: workload.label, on: renderer), for: workload.label)
            let known = [first.allocations, second.allocations]
            let layout = try await ring.submit(label: "Layout") { graph throws(RenderingError) in try graph.optimizeForGPU(known.joined().compactMap { $0 as? any MTLTexture }) }
            _ = try await ring.awaitCompletion(layout)
            let session = PipelinedSession(
                workload: workload, renderer: renderer, ring: ring, residency: residency, digests: digests, known: known, inFlight: try await ring.submitted(workload, frame: 0))
            try await session.settle()
            return session
        } catch {
            releaseResidency(residency, from: ring.commandQueue)
            throw error
        }
    }

    private func settle() async throws(any Error) {
        try await settle(after: median(of: 8), rounds: 12)
        allocatedBytes = renderer.device.currentAllocatedSize
    }

    private func settle(after previous: Int, rounds: Int) async throws(any Error) {
        let current = try await median(of: 8)
        let pending: Int? = rounds == 0 || Double(abs(current - previous)) <= 0.05 * Double(max(current, previous)) ? nil : current
        switch pending {
        case let sample?: try await settle(after: sample, rounds: rounds - 1)
        case nil: ()
        }
    }

    private func median(of remaining: Int, _ held: [Int] = []) async throws(any Error) -> Int {
        switch remaining {
        case 0: held.sorted()[held.count / 2]
        default: try await median(of: remaining - 1, held + [advance().gpuNs])
        }
    }

    internal func step(_ benchmark: Benchmark) async throws(any Error) {
        let sample = try await advance()
        benchmark.stopMeasurement()
        benchmark.measurement(MetalMetrics.gpuNs, sample.gpuNs)
        benchmark.measurement(MetalMetrics.encodeNs, sample.encodeNs)
        switch benchmark.configuration.metrics.first(where: { $0 == MetalMetrics.gpuAllocatedBytes }) {
        case let metric?: benchmark.measurement(metric, max(0, renderer.device.currentAllocatedSize - allocatedBytes))
        case nil: ()
        }
        benchmark.measurement(MetalMetrics.gpuBytes, sample.gpuBytes)
        benchmark.measurement(MetalMetrics.gpuCreatedBytes, sample.createdBytes)
        benchmark.measurement(MetalMetrics.gpuArgumentTables, sample.argumentTables)
    }

    private func advance() async throws(any Error) -> Sample {
        let prior = inFlight
        inFlight = try await ring.submitted(workload, frame: 1 - prior.frame)
        let metrics = try await ring.awaitCompletion(prior.submission)
        let gpuNs = try gpuNanoseconds(metrics, after: gpuEnd, for: workload.label)
        gpuEnd = metrics.gpuEndTime
        let reused = Set(known.joined().map { ObjectIdentifier($0) })
        let created = prior.allocations.filter { !reused.contains(ObjectIdentifier($0)) }
        known = known.suffix(ring.depth.rawValue - 1) + [prior.allocations]
        return Sample(gpuNs: gpuNs, encodeNs: prior.encodeNs, gpuBytes: totalSize(of: prior.allocations), createdBytes: totalSize(of: created), argumentTables: prior.argumentTables)
    }

    internal func finish() async throws(any Error) {
        defer { releaseResidency(residency, from: ring.commandQueue) }
        _ = try await ring.awaitCompletion(inFlight.submission)
        let last = try await digest(of: inFlight.output, for: workload.label, on: renderer)
        let isExpected = workload.evolves ? !digests.contains(last) : last == digests[inFlight.frame]
        try requireWorkload(isExpected, or: .frameChanged(workload.label))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal func elapsedNanoseconds(_ duration: Duration) -> Int { Int(duration / .nanoseconds(1)) }

internal func gpuNanoseconds(_ metrics: GPUCommitMetrics, after previousEnd: CFTimeInterval = 0, for label: @autoclosure () -> String) throws(WorkloadFailure) -> Int {
    let seconds = metrics.gpuEndTime - max(previousEnd, metrics.gpuStartTime)
    let nanoseconds = Int(exactly: (seconds * Double(BenchmarkTimeUnits.nanoseconds.factor)).rounded())
    return switch nanoseconds {
    case let value? where metrics.gpuStartTime > 0 && value > 0: value
    default: throw .intervalMissing("\(label()): GPU interval \(metrics.gpuStartTime)...\(metrics.gpuEndTime) after \(previousEnd)")
    }
}

private func totalSize(of allocations: [any MTLAllocation]) -> Int { allocations.reduce(0) { total, allocation in total + allocation.allocatedSize } }

internal func requireWorkload(_ holds: Bool, or failure: @autoclosure () -> WorkloadFailure) throws(WorkloadFailure) {
    let outcome: Result<Void, WorkloadFailure> = holds ? .success(()) : .failure(failure())
    try outcome.get()
}

internal func foldDigest(_ seed: UInt64, word: UInt64) -> UInt64 { (seed ^ word) &* fnvPrime }

internal func digest(of output: WorkloadOutput, for label: String, on renderer: Renderer) async throws(any Error) -> UInt64 {
    switch output {
    case .texture(let texture):
        let levels = try (0..<texture.mipmapLevelCount).map { level throws(WorkloadFailure) -> any MTLTexture in
            switch texture.makeTextureView(pixelFormat: texture.pixelFormat, textureType: texture.textureType, levels: level..<(level + 1), slices: 0..<texture.arrayLength) {
            case let view?: view
            case nil: throw .pixelsInvalid(label)
            }
        }
        let copies = try levels.map { view throws(RenderingError) in try makeTexture(device: renderer.device, width: view.width, height: view.height, pixelFormat: .rgba32Float) }
        _ = try await renderer.run(zip(copies, levels).map { copy, view in Pass("field_copy", bindings: [.texture(0): .texture(copy), .texture(1): .texture(view)]) }, bundle: EffectLibrary.bundle)
        let pixels = copies.map { copy in
            unsafe [SIMD4<Float>](unsafeUninitializedCapacity: copy.width * copy.height) { storage, count in
                unsafe storage.baseAddress.map { start in
                    unsafe copy.getBytes(start, bytesPerRow: copy.width * MemoryLayout<SIMD4<Float>>.stride, from: MTLRegionMake2D(0, 0, copy.width, copy.height), mipmapLevel: 0)
                }
                count = storage.count
            }
        }
        let finite = pixels.allSatisfy { level in level.allSatisfy { pixel in pixel.x.isFinite && pixel.y.isFinite && pixel.z.isFinite && pixel.w.isFinite } }
        let varied = pixels.allSatisfy { level in level.contains { pixel in pixel != level[0] } }
        try requireWorkload(finite && varied, or: .pixelsInvalid(label))
        return pixels.reduce(fnvOffsetBasis) { running, level in
            level.reduce(running) { hash, pixel in
                let lo = UInt64(pixel.x.bitPattern) | (UInt64(pixel.y.bitPattern) << 32)
                let hi = UInt64(pixel.z.bitPattern) | (UInt64(pixel.w.bitPattern) << 32)
                return foldDigest(foldDigest(hash, word: lo), word: hi)
            }
        }
    case .buffer(let buffer):
        let copy: any MTLBuffer =
            switch renderer.device.makeBuffer(length: buffer.length, options: .storageModeShared) {
            case let copy?: copy
            case nil: throw RenderingError.unavailable(.buffer(bytes: buffer.length))
            }
        _ = try await renderer.run([.copy(from: buffer, to: copy, size: buffer.length)])
        let bytes = unsafe [UInt8](UnsafeRawBufferPointer(start: copy.contents(), count: copy.length))
        try requireWorkload(bytes.contains(where: { byte in byte != bytes[0] }), or: .pixelsInvalid(label))
        return bytes.reduce(fnvOffsetBasis) { hash, byte in foldDigest(hash, word: UInt64(byte)) }
    }
}

internal func alternating(_ first: UInt64, _ second: UInt64, for label: String) throws(WorkloadFailure) -> [UInt64] {
    try requireWorkload(first != second, or: .framesAlike(label))
    return [first, second]
}

internal func prepareOnGPU<Value: Sendable>(on device: any MTLDevice, label: String, _ encode: (inout PassGraph) throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
    let ring = try FrameRing(device: device, depth: .double, label: "MetalBench.Setup.\(label)")
    var prepared: Value?
    let submission = try await ring.submit(label: label) { graph throws(RenderingError) in prepared = try encode(&graph) }
    _ = try await ring.awaitCompletion(submission)
    return switch prepared {
    case let value?: value
    case nil: throw RenderingError.unmet(.parameters)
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

private func releaseResidency(_ set: any MTLResidencySet, from queue: any MTL4CommandQueue) {
    queue.removeResidencySet(set)
    set.endResidency()
}

extension FrameRing {
    fileprivate func submitted(_ workload: WorkloadDescriptor, frame: Int) async throws(any Error) -> Submitted {
        let start = ContinuousClock.now
        var recording: (output: WorkloadOutput, retentions: SubmissionRetentions)?
        let submission = try await submit(label: workload.label) { graph throws(RenderingError) in
            let output = try workload.encode(frame, &graph)
            recording = (output, graph.residency.retentions)
        }
        let encodeNs = elapsedNanoseconds(ContinuousClock.now - start)
        return switch recording {
        case (let output, let retentions)?:
            Submitted(submission: submission, frame: frame, output: output, encodeNs: encodeNs, allocations: retentions.allocations, argumentTables: retentions.argumentTables.count)
        case nil: throw WorkloadFailure.pixelsInvalid(workload.label)
        }
    }

    fileprivate func completed(_ workload: WorkloadDescriptor, frame: Int) async throws(any Error) -> Submitted {
        let ticket = try await submitted(workload, frame: frame)
        _ = try await awaitCompletion(ticket.submission)
        return ticket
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

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerMetalWorkload(_ name: String, tags: [String: String], build: @escaping @Sendable () async throws(RenderingError) -> WorkloadDescriptor) {
    let opened = Mutex<PipelinedSession?>(nil)
    let metrics = [MetalMetrics.gpuNs, MetalMetrics.encodeNs, MetalMetrics.gpuAllocatedBytes, MetalMetrics.gpuCreatedBytes, MetalMetrics.gpuBytes, MetalMetrics.gpuArgumentTables]
    Benchmark(name, configuration: BenchmarkSupport.Measurement.current.configuration(tags: tags, timing: metrics)) { (benchmark: Benchmark, session: PipelinedSession) in
        try await session.step(benchmark)
    } setup: {
        let session = try await PipelinedSession.open(build())
        opened.withLock { held in held = session }
        return session
    } teardown: {
        try await opened.withLock { held in held.take() }?.finish()
    }
}

private func registerSurfaceEffect(
    _ name: String, tags: [String: String], evolves: Bool,
    _ prepare:
        @escaping @Sendable (SharedSurfaces) throws(RenderingError) -> (inputs: [any MTLAllocation], encode: @Sendable (any MTLTexture, EffectContext, inout PassGraph) throws(RenderingError) -> Void)
) {
    let resolution = Resolution.fullHD
    registerMetalWorkload(name, tags: tags.merging(["resolution": resolution.label]) { _, newest in newest }) { () async throws(RenderingError) in
        let surfaces = try sharedSurfaces(resolution)
        let prepared = try prepare(surfaces)
        return WorkloadDescriptor(label: name, outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + prepared.inputs, evolves: evolves) { frame, graph throws(RenderingError) in
            try prepared.encode(frame == 0 ? surfaces.naturalA : surfaces.naturalB, EffectContext(time: Double(frame) * 0.75 + 0.5), &graph)
        }
    }
}

internal func registerEffect(_ name: String, tags: [String: String] = [:], evolves: Bool = false, _ make: @escaping @Sendable (SharedSurfaces) throws(RenderingError) -> any ComputeEffect) {
    registerSurfaceEffect(name, tags: tags, evolves: evolves) { surfaces throws(RenderingError) in
        let effect = try make(surfaces)
        let session = ComputeEffectSession(device: surfaces.device)
        return (
            inputs: [],
            encode: { source, context, graph throws(RenderingError) in try effect.encode(source: source, destination: surfaces.output, context: context, budget: .full, session: session, into: &graph)
            }
        )
    }
}

internal func registerEffect(
    _ name: String, tags: [String: String] = [:], evolves: Bool = false, reading image: @escaping @Sendable (SharedSurfaces) throws(RenderingError) -> (any MTLTexture)?,
    _ make: @escaping @Sendable (SharedSurfaces) throws(RenderingError) -> any DrawnEffect
) {
    registerSurfaceEffect(name, tags: tags, evolves: evolves) { surfaces throws(RenderingError) in
        let effect = try make(surfaces)
        let session = ComputeEffectSession(device: surfaces.device)
        let input = try image(surfaces)
        return (
            inputs: input.map { texture -> [any MTLAllocation] in [texture] } ?? [],
            encode: { source, context, graph throws(RenderingError) in
                try effect.encode(source: source, image: input, destination: surfaces.output, context: context, budget: .full, session: session, into: &graph)
            }
        )
    }
}
