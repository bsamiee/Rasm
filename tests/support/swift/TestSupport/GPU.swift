internal import Concurrency
internal import Darwin
internal import Files
internal import Foundation
internal import Host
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

    private static let commands = Watchdog(limit: .seconds(3))

    public let device: any MTLDevice
    public let queue: any MTL4CommandQueue
    private let turn: MachineLock

    private static let shared = Result {
        let epoch = try ProcessInfo.processInfo.bootSessionUUID
        let device = try #require(MTLCreateSystemDefaultDevice(), "This host has no Metal device")
        let queue = try #require(device.makeMTL4CommandQueue(), "\(device.name) has no Metal 4 queue")
        return Self(device: device, queue: queue, turn: MachineLock(URL(filePath: "/tmp/gpu-tests.lock"), epoch: epoch.uuidString))
    }

    public static func provide(_ need: Need, to body: @Sendable (Self) async throws -> Void) async throws {
        let gpu = try shared.get()
        try #require(need.isMet(gpu.device), "\(gpu.device.name) lacks \(need.feature)")
        switch held {
        case nil: try await gpu.turn.withLock(recover: gpu.expectAnswer) { try await body(gpu) }
        case .some: try await body(gpu)
        }
    }

    package static func withoutShaderValidation(_ body: @Sendable (Self) async throws -> Void) async throws {
        let isExitTest =
            switch ExitTest.current {
            case .some: true
            case nil: false
            }
        try #require(isExitTest, "Shader validation can change only in a dedicated exit test")
        let setting = "MTL_SHADER_VALIDATION"
        let previous = ProcessInfo.processInfo.environment[setting]
        _ = try fileCall { unsafe unsetenv(setting) }
        try await Result { try await provide(.metal4, to: body) }.get {
            _ = try fileCall {
                switch previous {
                case let value?: unsafe setenv(setting, value, 1)
                case nil: unsafe unsetenv(setting)
                }
            }
        }
    }

    package func recoverAfterChildExit() async throws { try await turn.recoverBorrower { try await submit() } }

    private func expectAnswer(after holder: String) async throws {
        Issue.record("\(holder) left GPU work unfinished. Waiting for a recovery command.", severity: .warning)
        try await submit("The recovery command after \(holder)")
    }
}

// --- [SUBMISSION]

extension GPU {
    public func submit(
        _ work: String = "A GPU command", resident allocations: [any MTLAllocation] = [], sourceLocation: SourceLocation = #Testing::sourceLocation,
        _ encode: (any MTL4CommandBuffer) throws -> Void = { _ in }
    ) async throws {
        try await Self.commands.run(work, sourceLocation: sourceLocation) {
            try Task.checkCancellation()
            let allocator = try #require(device.makeCommandAllocator(), sourceLocation: sourceLocation)
            let commands = try #require(device.makeCommandBuffer(), sourceLocation: sourceLocation)
            let residency = try device.makeResidencySet(descriptor: MTLResidencySetDescriptor())
            residency.addAllocations(allocations)
            residency.commit()
            defer { withExtendedLifetime((allocator, commands, residency, allocations)) {} }
            commands.beginCommandBuffer(allocator: allocator)
            commands.useResidencySet(residency)
            do {
                defer { commands.endCommandBuffer() }
                try encode(commands)
            }
            let options = MTL4CommitOptions()
            let completed = Deferred<Void, any Error>()
            options.addFeedbackHandler { feedback in completed.resolve(with: feedback.error.map(Result.failure) ?? .success(())) }
            try Task.checkCancellation()
            queue.commit([commands], options: options)
            try await completed.wait().get()
            try Task.checkCancellation()
        }
    }

    public func dispatch(
        _ kernel: String, in library: any MTLLibrary, over threads: MTLSize, buffers: [any MTLBuffer] = [], textures: [any MTLTexture] = [], sourceLocation: SourceLocation = #Testing::sourceLocation
    ) async throws {
        let function = try #require(library.makeFunction(name: kernel), "The library holds no \(kernel)", sourceLocation: sourceLocation)
        let descriptor = MTLComputePipelineDescriptor()
        (descriptor.computeFunction, descriptor.shaderValidation) = (function, .enabled)
        let (pipeline, _) = try await device.makeComputePipelineState(descriptor: descriptor, options: [])
        try #require(pipeline.shaderValidation == .enabled, "\(kernel) compiled with shader validation \(pipeline.shaderValidation)", sourceLocation: sourceLocation)
        let layout = MTL4ArgumentTableDescriptor()
        (layout.maxBufferBindCount, layout.maxTextureBindCount) = (buffers.count, textures.count)
        let arguments = try device.makeArgumentTable(descriptor: layout)
        buffers.enumerated().forEach { index, buffer in arguments.setAddress(buffer.gpuAddress, index: index) }
        textures.enumerated().forEach { index, texture in arguments.setTexture(texture.gpuResourceID, index: index) }
        defer { withExtendedLifetime((pipeline, arguments)) {} }
        try await submit(kernel, resident: buffers + textures, sourceLocation: sourceLocation) { commands in
            let encoder = try #require(commands.makeComputeCommandEncoder(), sourceLocation: sourceLocation)
            let width = pipeline.threadExecutionWidth
            encoder.setComputePipelineState(pipeline)
            encoder.setArgumentTable(arguments)
            encoder.dispatchThreads(threadsPerGrid: threads, threadsPerThreadgroup: MTLSize(width: width, height: pipeline.maxTotalThreadsPerThreadgroup / width, depth: 1))
            encoder.endEncoding()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Trait where Self == Scoped<GPU> {
    public static var gpu: Self { Self(.metal4) }

    public static func gpu(_ feature: Comment, isMet: @escaping @Sendable (any MTLDevice) -> Bool) -> Self { Self(GPU.Need(feature, isMet: isMet)) }
}
