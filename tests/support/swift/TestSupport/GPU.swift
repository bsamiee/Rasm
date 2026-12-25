internal import Darwin
internal import Foundation
internal import MemberwiseInit
public import Metal
public import Testing

// --- [TYPES] ---------------------------------------------------------------------------

public struct GPU: CaseResource {
    @MemberwiseInit(.public) public struct Need: Sendable {
        public static let metal4 = Self("the Metal 4 family") { device in device.supportsFamily(.metal4) }

        @Init(.public, label: "_") fileprivate let feature: Comment
        @Init(.public, escaping: true) fileprivate let isMet: @Sendable (any MTLDevice) -> Bool
    }

    private static let bootSession = String(unsafeUninitializedCapacity: 64) { bytes in
        var size = bytes.count
        return unsafe sysctlbyname("kern.bootsessionuuid", bytes.baseAddress, &size, nil, 0) == 0 ? size - 1 : 0
    }
    private static let turn = MachineLock(.temporaryDirectory.appending(component: "gpu-tests.lock"), epoch: bootSession)
    private static let limit = Duration.seconds(3)
    private static let commands = Watchdog(limit: limit)

    public static let isSharedByCases = true

    public let device: any MTLDevice
    public let queue: any MTL4CommandQueue

    private static let shared = Result {
        let device = try #require(MTLCreateSystemDefaultDevice(), "This host has no Metal device")
        return Self(device: device, queue: try #require(device.makeMTL4CommandQueue(), "\(device.name) has no Metal 4 queue"))
    }

    public static func provide(_ need: Need, to body: @Sendable (Self) async throws -> Void) async throws {
        let consent: String? = ProcessInfo.processInfo.environment["GPU_TESTS"]
        try #require(consent == "1", "A GPU case can take the screen from whoever uses this Mac. Set TEST_RUNNER_GPU_TESTS=1 where nobody does")
        let gpu = try shared.get()
        try #require(need.isMet(gpu.device), "\(gpu.device.name) lacks \(need.feature)")
        switch held {
        case nil: try await turn.withLock(recover: gpu.expectAnswer) { try await body(gpu) }
        case .some: try await body(gpu)
        }
    }

    public static func withoutShaderValidation(_ body: @Sendable (Self) async throws -> Void) async throws {
        _ = unsafe unsetenv("MTL_SHADER_VALIDATION")
        try await provide(.metal4, to: body)
    }

    private func expectAnswer(after holder: String) async throws {
        let (answers, answer) = AsyncStream<Result<Void, any Error>>.makeStream()
        Task { answer.yield(await Result { try await send(resident: []) { _ in } }) }
        let silence = Task { answer.yield(await Result { try await Task.sleep(for: Self.limit) }.flatMap { .failure(Unanswered(holder: holder)) }) }
        defer { silence.cancel() }
        try #require(await answers.first { _ in true }, "The case was cancelled before the GPU answered").get()
        Issue.record("\(holder) held the GPU and ended unfinished, and the GPU answers again", severity: .warning)
    }
}

public struct Unanswered: Error, CustomStringConvertible {
    fileprivate let holder: String

    public var description: String { "\(holder) held the GPU and ended unfinished, and the GPU has answered no command since" }
}

extension Trait where Self == Scoped<GPU> {
    public static var gpu: Self { Self(.metal4) }

    public static func gpu(_ feature: Comment, isMet: @escaping @Sendable (any MTLDevice) -> Bool) -> Self { Self(GPU.Need(feature, isMet: isMet)) }
}

// --- [SUBMISSION] ----------------------------------------------------------------------

extension GPU {
    public func submit(resident allocations: [any MTLAllocation], sourceLocation: SourceLocation = #Testing::sourceLocation, _ encode: (any MTL4CommandBuffer) throws -> Void) async throws {
        try await Self.commands.run("A GPU command", sourceLocation: sourceLocation) { try await send(resident: allocations, encode) }
    }

    private func send(resident allocations: [any MTLAllocation], _ encode: (any MTL4CommandBuffer) throws -> Void) async throws {
        let allocator = try #require(device.makeCommandAllocator())
        let commands = try #require(device.makeCommandBuffer())
        let residency = try device.makeResidencySet(descriptor: MTLResidencySetDescriptor())
        residency.addAllocations(allocations)
        residency.commit()
        defer { withExtendedLifetime((allocator, commands, residency)) {} }
        commands.beginCommandBuffer(allocator: allocator)
        commands.useResidencySet(residency)
        do {
            defer { commands.endCommandBuffer() }
            try encode(commands)
        }
        let options = MTL4CommitOptions()
        try await withCheckedThrowingContinuation { (completed: CheckedContinuation<Void, any Error>) in
            options.addFeedbackHandler { feedback in completed.resume(with: feedback.error.map(Result.failure) ?? .success(())) }
            queue.commit([commands], options: options)
        }
    }

    public func dispatch(
        _ kernel: String, in library: any MTLLibrary, over threads: MTLSize, buffers: [any MTLBuffer] = [], textures: [any MTLTexture] = [], sourceLocation: SourceLocation = #Testing::sourceLocation
    ) async throws {
        let function = try #require(library.makeFunction(name: kernel), "The library holds no \(kernel)")
        let descriptor = MTLComputePipelineDescriptor()
        (descriptor.computeFunction, descriptor.shaderValidation) = (function, .enabled)
        let (pipeline, _) = try await device.makeComputePipelineState(descriptor: descriptor, options: [])
        let layout = MTL4ArgumentTableDescriptor()
        (layout.maxBufferBindCount, layout.maxTextureBindCount) = (buffers.count, textures.count)
        let arguments = try device.makeArgumentTable(descriptor: layout)
        buffers.enumerated().forEach { index, buffer in arguments.setAddress(buffer.gpuAddress, index: index) }
        textures.enumerated().forEach { index, texture in arguments.setTexture(texture.gpuResourceID, index: index) }
        defer { withExtendedLifetime((pipeline, arguments)) {} }
        try await submit(resident: buffers + textures, sourceLocation: sourceLocation) { commands in
            let encoder = try #require(commands.makeComputeCommandEncoder())
            let width = pipeline.threadExecutionWidth
            encoder.setComputePipelineState(pipeline)
            encoder.setArgumentTable(arguments)
            encoder.dispatchThreads(threadsPerGrid: threads, threadsPerThreadgroup: MTLSize(width: width, height: pipeline.maxTotalThreadsPerThreadgroup / width, depth: 1))
            encoder.endEncoding()
        }
    }
}

// --- [REFLECTION] ----------------------------------------------------------------------

extension Collection<any MTLBinding> {
    public func expectBuffer<Layout>(_: Layout.Type, at index: Int, fields: [PartialKeyPath<Layout>] = [], sourceLocation: SourceLocation = #Testing::sourceLocation) throws {
        let reflected = first { binding in binding.type == .buffer && binding.index == index } as? any MTLBufferBinding
        let buffer = try #require(reflected, "No buffer \(index) for \(Layout.self)", sourceLocation: sourceLocation)
        let element = buffer.bufferPointerType
        let members = (buffer.bufferStructType ?? element?.elementStructType())?.members ?? []
        #expect(buffer.isUsed, "\(buffer.name) is read by no stage", sourceLocation: sourceLocation)
        #expect(element?.dataSize ?? buffer.bufferDataSize == MemoryLayout<Layout>.stride, "Stride of \(buffer.name)", sourceLocation: sourceLocation)
        #expect(element?.alignment ?? buffer.bufferAlignment == MemoryLayout<Layout>.alignment, "Alignment of \(buffer.name)", sourceLocation: sourceLocation)
        let offsets = fields.map { field in MemoryLayout<Layout>.offset(of: field) }
        #expect(fields.isEmpty || members.map(\.offset) == offsets, "Offsets of \(members.map(\.name)) in \(buffer.name)", sourceLocation: sourceLocation)
    }
}
