public import Encoding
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

    public init(in bindings: [any MTLBinding], index: Int) throws(MetalOracleError) {
        let binding: any MTLBufferBinding =
            switch bindings.first(where: { binding in binding.type == .buffer && binding.index == index }) as? any MTLBufferBinding {
            case let binding?: binding
            case nil: throw MetalOracleError(subject: "buffer \(index)", reason: .reflectionUnavailable)
            }
        let structType = binding.bufferStructType ?? binding.bufferPointerType?.elementStructType()
        self.init(
            name: binding.name, index: binding.index, dataSize: binding.bufferPointerType?.dataSize ?? binding.bufferDataSize,
            memberOffsets: Dictionary(uniqueKeysWithValues: (structType?.members ?? []).map { member in (member.name, member.offset) }))
    }
}

public struct TexelParityResult: Equatable, Sendable {
    public let maxAbsoluteDifference: Float
    public let mismatchedCount: Int
    public let totalComponents: Int

    public var isExactWithinTolerance: Bool { mismatchedCount == 0 }
}

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage public struct MetalOracleError: DomainError {
    @ErrorReason public enum Reason {
        case deviceUnavailable(String)
        case resourceCreationFailed(NSError?)
        case functionNotFound
        case compilationFailed(NSError)
        case reflectionUnavailable
        case layoutMismatch(String)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class MetalOracleHarness: Sendable {
    // --- [STATE]

    public let device: any MTLDevice
    public let commandQueue: any MTL4CommandQueue
    public let sharedEvent: any MTLSharedEvent
    private let nextSignalValue = Mutex<UInt64>(0)

    public init() throws(MetalOracleError) {
        let device: any MTLDevice =
            switch MTLCreateSystemDefaultDevice() {
            case let device? where device.supportsFamily(.metal4): device
            case let device?: throw MetalOracleError(subject: device.name, reason: .deviceUnavailable("Metal 4 family unsupported"))
            case nil: throw MetalOracleError(subject: "Metal", reason: .deviceUnavailable("no system Metal device"))
            }
        self.device = device
        commandQueue = try Self.requiredResource(device.makeMTL4CommandQueue(), subject: "MTL4CommandQueue")
        sharedEvent = try Self.requiredResource(device.makeSharedEvent(), subject: "MTLSharedEvent")
    }

    // --- [CONTRACTS]

    public func loadLibrary(url: URL) throws(MetalOracleError) -> any MTLLibrary {
        try MetalOracleError.catching(subject: url.lastPathComponent, as: { (error: any Error) in .compilationFailed(error as NSError) }) { try device.makeLibrary(URL: url) }
    }

    public func verifySwiftUIShader(_ shader: Shader, usage: Shader.UsageType) async throws(MetalOracleError) {
        try await MetalOracleError.catching(subject: "SwiftUI shader", as: { (error: any Error) in .compilationFailed(error as NSError) }) { try await shader.compile(as: usage) }
    }

    public func reflectComputeBindings(in library: any MTLLibrary, functionName: String) async throws(MetalOracleError) -> [any MTLBinding] {
        let pipeline = try await computePipeline(in: library, functionName: functionName, reflection: [.bindingInfo, .bufferTypeInfo])
        switch pipeline.reflection?.bindings {
        case let bindings?: return bindings
        case nil: throw .init(subject: functionName, reason: .reflectionUnavailable)
        }
    }

    public static func verifyStructLayout<T>(_: T.Type, against contract: BufferBindingContract, expectedOffsets: [String: Int]) throws(MetalOracleError) {
        let swiftStride: Int = MemoryLayout<T>.stride
        switch contract.dataSize {
        case swiftStride:
            let mismatch = expectedOffsets.lazy.compactMap { memberName, expectedOffset -> MetalOracleError? in
                switch contract.memberOffsets[memberName] {
                case let actualOffset? where actualOffset == expectedOffset: nil
                case let actualOffset?: .init(subject: "\(contract.name).\(memberName)", reason: .layoutMismatch("Metal offset \(actualOffset) != expected \(expectedOffset)"))
                case nil: .init(subject: contract.name, reason: .layoutMismatch("missing Metal member \(memberName)"))
                }
            }.first
            switch mismatch {
            case let mismatch?: throw mismatch
            case nil: return
            }
        default: throw .init(subject: contract.name, reason: .layoutMismatch("Metal size \(contract.dataSize) != Swift stride \(swiftStride)"))
        }
    }

    // --- [EXECUTION]

    public func makeBuffer<T: BitwiseCopyable>(copying value: T) throws(MetalOracleError) -> any MTLBuffer {
        let length: Int = MemoryLayout<T>.stride
        let buffer = try Self.requiredResource(device.makeBuffer(length: length, options: .storageModeShared), subject: "MTLBuffer (\(length) bytes)")
        withUnsafeBytes(of: value) { source in _ = unsafe source.baseAddress.map { base in unsafe buffer.contents().copyMemory(from: base, byteCount: source.count) } }
        return buffer
    }

    public func makeTexture(
        width: Int, height: Int, pixelFormat: MTLPixelFormat = .rgba8Unorm, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget]
    ) throws(MetalOracleError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = usage
        return try Self.requiredResource(device.makeTexture(descriptor: descriptor), subject: "MTLTexture (\(width)x\(height))")
    }

    public func makeTexture<Texel: BitwiseCopyable>(
        width: Int, height: Int, pixelFormat: MTLPixelFormat = .rgba8Unorm, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget], texel: (_ x: Int, _ y: Int) -> Texel
    ) throws(MetalOracleError) -> any MTLTexture {
        let texture = try makeTexture(width: width, height: height, pixelFormat: pixelFormat, usage: usage)
        Self.upload((0..<(width * height)).map { index in texel(index % width, index / width) }, to: texture, region: MTLRegionMake2D(0, 0, width, height))
        return texture
    }

    public static func upload<Texel: BitwiseCopyable>(_ texels: [Texel], to texture: any MTLTexture, region: MTLRegion, mipmapLevel: Int = 0) {
        precondition(texels.count >= region.size.width * region.size.height, "\(texels.count) texels leave part of a \(region.size.width)x\(region.size.height) region unwritten")
        texels.withUnsafeBytes { source in
            _ = unsafe source.baseAddress.map { base in unsafe texture.replace(region: region, mipmapLevel: mipmapLevel, withBytes: base, bytesPerRow: region.size.width * MemoryLayout<Texel>.stride) }
        }
    }

    public func runCompute(
        library: any MTLLibrary, functionName: String, gridSize: MTLSize, threadgroupSize: MTLSize, residentAllocations: [any MTLAllocation] = [], maxBufferBindings: Int = 8,
        maxTextureBindings: Int = 4, configure: (any MTL4ArgumentTable) -> Void
    ) async throws(MetalOracleError) {
        let pipeline = try await computePipeline(in: library, functionName: functionName)
        let tableDescriptor = MTL4ArgumentTableDescriptor()
        tableDescriptor.maxBufferBindCount = maxBufferBindings
        tableDescriptor.maxTextureBindCount = maxTextureBindings
        let argumentTable: any MTL4ArgumentTable = try MetalOracleError.catching(subject: "MTL4ArgumentTable", as: { (error: any Error) in .resourceCreationFailed(error as NSError) }) {
            try device.makeArgumentTable(descriptor: tableDescriptor)
        }
        configure(argumentTable)

        let residencyDescriptor = MTLResidencySetDescriptor()
        residencyDescriptor.initialCapacity = residentAllocations.count
        let residencySet: any MTLResidencySet = try MetalOracleError.catching(subject: "MTLResidencySet", as: { (error: any Error) in .resourceCreationFailed(error as NSError) }) {
            try device.makeResidencySet(descriptor: residencyDescriptor)
        }
        residencySet.addAllocations(residentAllocations)
        residencySet.commit()

        let allocator = try Self.requiredResource(device.makeCommandAllocator(), subject: "MTL4CommandAllocator")
        let commandBuffer = try Self.requiredResource(device.makeCommandBuffer(), subject: "MTL4CommandBuffer")
        commandBuffer.beginCommandBuffer(allocator: allocator)
        commandBuffer.useResidencySets([residencySet])
        let encoder = try Self.requiredResource(commandBuffer.makeComputeCommandEncoder(), subject: "MTL4ComputeCommandEncoder")
        encoder.setComputePipelineState(pipeline)
        encoder.setArgumentTable(argumentTable)
        encoder.dispatchThreads(threadsPerGrid: gridSize, threadsPerThreadgroup: threadgroupSize)
        encoder.endEncoding()
        commandBuffer.endCommandBuffer()

        let signalTarget: UInt64 = nextSignalValue.withLock { value in
            value += 1
            commandQueue.commit([commandBuffer])
            commandQueue.signalEvent(sharedEvent, value: value)
            return value
        }

        let listener = MTLSharedEventListener()
        await withCheckedContinuation { continuation in sharedEvent.notify(listener, atValue: signalTarget) { _, _ in continuation.resume() } }
        withExtendedLifetime((listener, residencySet, residentAllocations, argumentTable, pipeline, commandBuffer, allocator)) {}
    }

    // --- [PARITY]

    public static func readTexels<Component: BitwiseCopyable & ExpressibleByIntegerLiteral>(from texture: any MTLTexture, region: MTLRegion? = nil, as _: Component.Type = UInt8.self) -> [Component] {
        let region = region ?? MTLRegionMake2D(0, 0, texture.width, texture.height)
        let componentsPerRow: Int = region.size.width * 4
        var output = [Component](repeating: 0, count: componentsPerRow * region.size.height)
        output.withUnsafeMutableBytes { destination in
            _ = unsafe destination.baseAddress.map { base in unsafe texture.getBytes(base, bytesPerRow: componentsPerRow * MemoryLayout<Component>.stride, from: region, mipmapLevel: 0) }
        }
        return output
    }

    public static func compareRGBA8(_ actual: [UInt8], expected: [UInt8], tolerance: UInt8 = 1) -> TexelParityResult {
        let summary: (maxDiff: UInt8, mismatches: Int) = zip(actual, expected).reduce((maxDiff: UInt8(0), mismatches: 0)) { state, pair in
            let diff: UInt8 = pair.0 >= pair.1 ? pair.0 - pair.1 : pair.1 - pair.0
            return (max(state.maxDiff, diff), state.mismatches + (diff > tolerance ? 1 : 0))
        }
        return TexelParityResult(
            maxAbsoluteDifference: Float(summary.maxDiff) / 255.0, mismatchedCount: summary.mismatches + abs(actual.count - expected.count), totalComponents: max(actual.count, expected.count))
    }

    public static func compareFloat(_ actual: [Float], expected: [Float], tolerance: Float = 2e-3) -> TexelParityResult {
        let summary: (maxDiff: Float, mismatches: Int) = zip(actual, expected).reduce((maxDiff: Float(0), mismatches: 0)) { state, pair in
            let diff: Float = abs(pair.0 - pair.1)
            return (diff > state.maxDiff ? diff : state.maxDiff, state.mismatches + (diff.isNaN || diff > tolerance ? 1 : 0))
        }
        return TexelParityResult(maxAbsoluteDifference: summary.maxDiff, mismatchedCount: summary.mismatches + abs(actual.count - expected.count), totalComponents: max(actual.count, expected.count))
    }

    // --- [PIPELINE]

    private static func requiredResource<Resource>(_ resource: Resource?, subject: String) throws(MetalOracleError) -> Resource {
        switch resource {
        case let resource?: resource
        case nil: throw .init(subject: subject, reason: .resourceCreationFailed(nil))
        }
    }

    private func makeCompiler() throws(MetalOracleError) -> any MTL4Compiler {
        try MetalOracleError.catching(subject: "MTL4Compiler", as: { (error: any Error) in .resourceCreationFailed(error as NSError) }) {
            try device.makeCompiler(descriptor: MTL4CompilerDescriptor())
        }
    }

    private func computePipeline(in library: any MTLLibrary, functionName: String, reflection: MTL4ShaderReflection = []) async throws(MetalOracleError) -> any MTLComputePipelineState {
        let baseDescriptor = MTL4LibraryFunctionDescriptor()
        baseDescriptor.library = library
        baseDescriptor.name =
            switch library.functionNames.first(where: { name in name == functionName }) {
            case let name?: name
            case nil: throw MetalOracleError(subject: functionName, reason: .functionNotFound)
            }

        let constants = library.makeFunction(name: functionName)?.functionConstantsDictionary
        let functionDescriptor: MTL4FunctionDescriptor =
            constants?.isEmpty == false
            ? {
                let specialized = MTL4SpecializedFunctionDescriptor()
                specialized.functionDescriptor = baseDescriptor
                specialized.constantValues = MTLFunctionConstantValues()
                return specialized
            }() : baseDescriptor

        let options = MTL4PipelineOptions()
        options.shaderReflection = reflection

        let pipelineDescriptor = MTL4ComputePipelineDescriptor()
        pipelineDescriptor.computeFunctionDescriptor = functionDescriptor
        pipelineDescriptor.options = options
        let compiler = try makeCompiler()
        do { return try await compiler.makeComputePipelineState(descriptor: pipelineDescriptor, compilerTaskOptions: nil) } catch {
            throw .init(subject: functionName, reason: .compilationFailed(error as NSError))
        }
    }
}
