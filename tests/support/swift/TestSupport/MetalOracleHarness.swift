public import Foundation
public import Metal
public import SwiftUI

internal import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

public struct BufferBindingContract: Equatable, Sendable {
    public let name: String
    public let index: Int
    public let dataSize: Int
    public let memberOffsets: [String: Int]

    public init(name: String, index: Int, dataSize: Int, memberOffsets: [String: Int]) {
        self.name = name
        self.index = index
        self.dataSize = dataSize
        self.memberOffsets = memberOffsets
    }
}

public struct TexelParityResult: Equatable, Sendable {
    public let maxAbsoluteDifference: Float
    public let mismatchedCount: Int
    public let totalComponents: Int

    public var isExactWithinTolerance: Bool {
        mismatchedCount == 0
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

public enum MetalOracleError: Error, Equatable, Sendable {
    case deviceUnavailable(String)
    case resourceCreationFailed(String)
    case compilationFailed(String)
    case reflectionUnavailable(String)
    case layoutMismatch(String)
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class MetalOracleHarness: Sendable {
    // --- [STATE]

    public let device: any MTLDevice
    public let commandQueue: any MTL4CommandQueue
    public let sharedEvent: any MTLSharedEvent
    private let nextSignalValue = Mutex<UInt64>(0)

    public init() throws(MetalOracleError) {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw .deviceUnavailable("no system Metal device")
        }
        guard device.supportsFamily(.metal4) else {
            throw .deviceUnavailable("Metal 4 family unsupported")
        }
        guard let commandQueue = device.makeMTL4CommandQueue() else {
            throw .resourceCreationFailed("MTL4CommandQueue")
        }
        guard let sharedEvent = device.makeSharedEvent() else {
            throw .resourceCreationFailed("MTLSharedEvent")
        }
        self.device = device
        self.commandQueue = commandQueue
        self.sharedEvent = sharedEvent
    }

    // --- [CONTRACTS]

    public func loadLibrary(url: URL) throws(MetalOracleError) -> any MTLLibrary {
        try catching({ error in .compilationFailed("library \(url.lastPathComponent): \(error.localizedDescription)") }) {
            try device.makeLibrary(URL: url)
        }
    }

    public func verifySwiftUIShader(_ shader: Shader, usage: Shader.UsageType) async throws(MetalOracleError) {
        try await catching({ error in .compilationFailed(error.localizedDescription) }) {
            try await shader.compile(as: usage)
        }
    }

    public func reflectComputeBindings(in library: any MTLLibrary, functionName: String) throws(MetalOracleError) -> [BufferBindingContract] {
        guard library.functionNames.contains(functionName) else {
            throw .compilationFailed("function \(functionName) not found")
        }
        let compiler: any MTL4Compiler = try makeCompiler()
        let pipeline: any MTLComputePipelineState = try catching({ error in .compilationFailed(error.localizedDescription) }) {
            try compiler.makeComputePipelineState(
                descriptor: Self.computePipelineDescriptor(in: library, functionName: functionName, reflection: [.bindingInfo, .bufferTypeInfo]),
                compilerTaskOptions: nil,
            )
        }
        guard let bindings = pipeline.reflection?.bindings else {
            throw .reflectionUnavailable(functionName)
        }
        return bindings.compactMap { binding in
            guard binding.type == .buffer, let bufferBinding = binding as? any MTLBufferBinding else {
                return nil
            }
            let offsets: [String: Int] =
                bufferBinding.bufferStructType.map { structType in
                    Dictionary(uniqueKeysWithValues: structType.members.map { member in (member.name, member.offset) })
                } ?? [:]
            return BufferBindingContract(
                name: bufferBinding.name,
                index: bufferBinding.index,
                dataSize: bufferBinding.bufferDataSize,
                memberOffsets: offsets,
            )
        }
    }

    public static func verifyStructLayout<T>(
        _: T.Type,
        against contract: BufferBindingContract,
        expectedOffsets: [String: Int],
    ) throws(MetalOracleError) {
        let swiftStride: Int = MemoryLayout<T>.stride
        guard contract.dataSize == swiftStride else {
            throw .layoutMismatch("\(contract.name): Metal size \(contract.dataSize) != Swift stride \(swiftStride)")
        }
        for (memberName, expectedOffset) in expectedOffsets {
            guard let actualOffset = contract.memberOffsets[memberName] else {
                throw .layoutMismatch("\(contract.name): missing Metal member \(memberName)")
            }
            guard actualOffset == expectedOffset else {
                throw .layoutMismatch("\(contract.name).\(memberName): Metal offset \(actualOffset) != expected \(expectedOffset)")
            }
        }
    }

    // --- [EXECUTION]

    public func makeBuffer<T: BitwiseCopyable>(copying value: T) throws(MetalOracleError) -> any MTLBuffer {
        let length: Int = MemoryLayout<T>.stride
        guard let buffer = device.makeBuffer(length: length, options: .storageModeShared) else {
            throw .resourceCreationFailed("MTLBuffer (\(length) bytes)")
        }
        withUnsafeBytes(of: value) { source in
            if let base = source.baseAddress {
                unsafe buffer.contents().copyMemory(from: base, byteCount: source.count)
            }
        }
        return buffer
    }

    public func makeTexture(
        width: Int,
        height: Int,
        pixelFormat: MTLPixelFormat = .rgba8Unorm,
        usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget],
    ) throws(MetalOracleError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat,
            width: width,
            height: height,
            mipmapped: false,
        )
        descriptor.storageMode = .shared
        descriptor.usage = usage
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw .resourceCreationFailed("MTLTexture (\(width)x\(height))")
        }
        return texture
    }

    public func runCompute(
        library: any MTLLibrary,
        functionName: String,
        gridSize: MTLSize,
        threadgroupSize: MTLSize,
        residentAllocations: [any MTLAllocation] = [],
        maxBufferBindings: Int = 8,
        maxTextureBindings: Int = 4,
        configure: (any MTL4ArgumentTable) -> Void,
    ) async throws(MetalOracleError) {
        guard library.functionNames.contains(functionName) else {
            throw .compilationFailed("function \(functionName) not found")
        }
        let compiler: any MTL4Compiler = try makeCompiler()
        let pipeline: any MTLComputePipelineState = try await catching({ error in .compilationFailed(error.localizedDescription) }) {
            try await compiler.makeComputePipelineState(
                descriptor: Self.computePipelineDescriptor(in: library, functionName: functionName),
                compilerTaskOptions: nil,
            )
        }

        let tableDescriptor = MTL4ArgumentTableDescriptor()
        tableDescriptor.maxBufferBindCount = maxBufferBindings
        tableDescriptor.maxTextureBindCount = maxTextureBindings
        let argumentTable: any MTL4ArgumentTable = try catching({ error in .resourceCreationFailed("MTL4ArgumentTable: \(error.localizedDescription)") }) {
            try device.makeArgumentTable(descriptor: tableDescriptor)
        }
        configure(argumentTable)

        let residencyDescriptor = MTLResidencySetDescriptor()
        residencyDescriptor.initialCapacity = residentAllocations.count
        let residencySet: any MTLResidencySet = try catching({ error in .resourceCreationFailed("MTLResidencySet: \(error.localizedDescription)") }) {
            try device.makeResidencySet(descriptor: residencyDescriptor)
        }
        if !residentAllocations.isEmpty {
            residencySet.addAllocations(residentAllocations)
        }
        residencySet.commit()

        guard let allocator = device.makeCommandAllocator() else {
            throw .resourceCreationFailed("MTL4CommandAllocator")
        }
        guard let commandBuffer = device.makeCommandBuffer() else {
            throw .resourceCreationFailed("MTL4CommandBuffer")
        }
        commandBuffer.beginCommandBuffer(allocator: allocator)
        commandBuffer.useResidencySets([residencySet])
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw .resourceCreationFailed("MTL4ComputeCommandEncoder")
        }
        encoder.setComputePipelineState(pipeline)
        encoder.setArgumentTable(argumentTable)
        encoder.dispatchThreads(threadsPerGrid: gridSize, threadsPerThreadgroup: threadgroupSize)
        encoder.endEncoding()
        commandBuffer.endCommandBuffer()

        let signalTarget: UInt64 = nextSignalValue.withLock { value in
            value += 1
            return value
        }
        commandQueue.commit([commandBuffer])
        commandQueue.signalEvent(sharedEvent, value: signalTarget)

        let listener = MTLSharedEventListener()
        await withCheckedContinuation { continuation in
            sharedEvent.notify(listener, atValue: signalTarget) { _, _ in
                continuation.resume()
            }
        }
        _ = residencySet
    }

    // --- [PARITY]

    public static func readRGBA8Texels(from texture: any MTLTexture) -> [UInt8] {
        let width: Int = texture.width
        let height: Int = texture.height
        let bytesPerRow: Int = width * 4
        var output = [UInt8](repeating: 0, count: bytesPerRow * height)
        output.withUnsafeMutableBytes { destination in
            if let base = destination.baseAddress {
                unsafe texture.getBytes(
                    base,
                    bytesPerRow: bytesPerRow,
                    from: MTLRegionMake2D(0, 0, width, height),
                    mipmapLevel: 0,
                )
            }
        }
        return output
    }

    public static func compareRGBA8(_ actual: [UInt8], expected: [UInt8], tolerance: UInt8 = 1) -> TexelParityResult {
        let summary: (maxDiff: UInt8, mismatches: Int) = zip(actual, expected).reduce((maxDiff: UInt8(0), mismatches: 0)) { state, pair in
            let diff: UInt8 = pair.0 >= pair.1 ? pair.0 - pair.1 : pair.1 - pair.0
            return (max(state.maxDiff, diff), state.mismatches + (diff > tolerance ? 1 : 0))
        }
        return TexelParityResult(
            maxAbsoluteDifference: Float(summary.maxDiff) / 255.0,
            mismatchedCount: summary.mismatches + abs(actual.count - expected.count),
            totalComponents: max(actual.count, expected.count),
        )
    }

    public static func compareFloat(_ actual: [Float], expected: [Float], tolerance: Float = 2e-3) -> TexelParityResult {
        let summary: (maxDiff: Float, mismatches: Int) = zip(actual, expected).reduce((maxDiff: Float(0), mismatches: 0)) { state, pair in
            let diff: Float = abs(pair.0 - pair.1)
            return (diff > state.maxDiff ? diff : state.maxDiff, state.mismatches + (diff.isNaN || diff > tolerance ? 1 : 0))
        }
        return TexelParityResult(
            maxAbsoluteDifference: summary.maxDiff,
            mismatchedCount: summary.mismatches + abs(actual.count - expected.count),
            totalComponents: max(actual.count, expected.count),
        )
    }

    // --- [PIPELINE]

    private func makeCompiler() throws(MetalOracleError) -> any MTL4Compiler {
        try catching({ error in .resourceCreationFailed("MTL4Compiler: \(error.localizedDescription)") }) {
            try device.makeCompiler(descriptor: MTL4CompilerDescriptor())
        }
    }

    private static func computePipelineDescriptor(
        in library: any MTLLibrary,
        functionName: String,
        reflection: MTL4ShaderReflection = [],
    ) -> sending MTL4ComputePipelineDescriptor {
        let baseDescriptor = MTL4LibraryFunctionDescriptor()
        baseDescriptor.library = library
        baseDescriptor.name = functionName

        let functionDescriptor: MTL4FunctionDescriptor
        if library.makeFunction(name: functionName)?.functionConstantsDictionary.isEmpty == false {
            let specialized = MTL4SpecializedFunctionDescriptor()
            specialized.functionDescriptor = baseDescriptor
            specialized.constantValues = MTLFunctionConstantValues()
            functionDescriptor = specialized
        } else {
            functionDescriptor = baseDescriptor
        }

        let options = MTL4PipelineOptions()
        options.shaderReflection = reflection

        let pipelineDescriptor = MTL4ComputePipelineDescriptor()
        pipelineDescriptor.computeFunctionDescriptor = functionDescriptor
        pipelineDescriptor.options = options
        return pipelineDescriptor
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func catching<Value>(
    _ mapError: (any Error) -> MetalOracleError,
    _ operation: () throws -> Value,
) throws(MetalOracleError) -> Value {
    do {
        return try operation()
    } catch {
        throw mapError(error)
    }
}

private func catching<Value>(
    _ mapError: (any Error) -> MetalOracleError,
    _ operation: () async throws -> Value,
) async throws(MetalOracleError) -> Value {
    do {
        return try await operation()
    } catch {
        throw mapError(error)
    }
}
