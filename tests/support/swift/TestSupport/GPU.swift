internal import Dispatch
public import Metal
public import Testing

// --- [TYPES] ---------------------------------------------------------------------------

public struct GPU: CaseResource {
    public struct Need: Sendable {
        fileprivate let feature: Comment
        fileprivate let isMet: @Sendable (any MTLDevice) -> Bool

        public init(_ feature: Comment, isMet: @escaping @Sendable (any MTLDevice) -> Bool) { (self.feature, self.isMet) = (feature, isMet) }
    }

    private static let commandLimit = DispatchTimeInterval.seconds(10)

    public let device: any MTLDevice
    public let queue: any MTL4CommandQueue

    private static let shared = Result {
        let device = try #require(MTLCreateSystemDefaultDevice(), "This host has no Metal device")
        return Self(device: device, queue: try #require(device.makeMTL4CommandQueue(), "\(device.name) has no Metal 4 queue"))
    }

    public static func provide(_ need: Need, to body: @Sendable (Self) async throws -> Void) async throws {
        let gpu = try shared.get()
        try #require(need.isMet(gpu.device), "\(gpu.device.name) lacks \(need.feature)")
        try await body(gpu)
    }
}

extension Trait where Self == Scoped<GPU> {
    public static var gpu: Self { gpu("the Metal 4 family") { device in device.supportsFamily(.metal4) } }

    public static func gpu(_ feature: Comment, isMet: @escaping @Sendable (any MTLDevice) -> Bool) -> Self { Self(GPU.Need(feature, isMet: isMet)) }
}

// --- [SUBMISSION] ----------------------------------------------------------------------

extension GPU {
    public func submit(resident allocations: [any MTLAllocation], _ encode: (any MTL4CommandBuffer) throws -> Void) async throws {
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
        let overdue = DispatchWorkItem { fatalError("A GPU command passed its limit, and other programs cannot draw until it ends") }
        defer { overdue.cancel() }
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + Self.commandLimit, execute: overdue)
        try await withCheckedThrowingContinuation { (completed: CheckedContinuation<Void, any Error>) in
            options.addFeedbackHandler { feedback in completed.resume(with: feedback.error.map(Result.failure) ?? .success(())) }
            queue.commit([commands], options: options)
        }
    }

    public func dispatch(_ kernel: String, in library: any MTLLibrary, over threads: MTLSize, buffers: [any MTLBuffer] = [], textures: [any MTLTexture] = []) async throws {
        let function = try #require(library.makeFunction(name: kernel), "The library holds no \(kernel)")
        let pipeline = try await device.makeComputePipelineState(function: function)
        let layout = MTL4ArgumentTableDescriptor()
        (layout.maxBufferBindCount, layout.maxTextureBindCount) = (buffers.count, textures.count)
        let arguments = try device.makeArgumentTable(descriptor: layout)
        buffers.enumerated().forEach { index, buffer in arguments.setAddress(buffer.gpuAddress, index: index) }
        textures.enumerated().forEach { index, texture in arguments.setTexture(texture.gpuResourceID, index: index) }
        defer { withExtendedLifetime((pipeline, arguments)) {} }
        try await submit(resident: buffers + textures) { commands in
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
