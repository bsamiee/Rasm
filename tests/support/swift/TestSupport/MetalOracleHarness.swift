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

    public init(in bindings: [any MTLBinding], index: Int) throws(DomainError<MetalOracleReason>) {
        guard let binding = bindings.first(where: { binding in binding.type == .buffer && binding.index == index }) as? any MTLBufferBinding else {
            throw .init(subject: "buffer \(index)", reason: .reflectionUnavailable)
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

@ErrorReason public enum MetalOracleReason {
    case deviceUnavailable(String)
    case resourceCreationFailed(NSError?)
    case functionNotFound
    case compilationFailed(NSError)
    case reflectionUnavailable
    case layoutMismatch(String)
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class MetalOracleHarness: Sendable {
    // --- [STATE]

    public let device: any MTLDevice
    public let commandQueue: any MTL4CommandQueue
    public let sharedEvent: any MTLSharedEvent
    private let nextSignalValue = Mutex<UInt64>(0)

    public init() throws(DomainError<MetalOracleReason>) {
        guard let device = MTLCreateSystemDefaultDevice() else { throw .init(subject: "Metal", reason: .deviceUnavailable("no system Metal device")) }
        guard device.supportsFamily(.metal4) else { throw .init(subject: device.name, reason: .deviceUnavailable("Metal 4 family unsupported")) }
        guard let commandQueue = device.makeMTL4CommandQueue() else { throw .init(subject: "MTL4CommandQueue", reason: .resourceCreationFailed(nil)) }
        guard let sharedEvent = device.makeSharedEvent() else { throw .init(subject: "MTLSharedEvent", reason: .resourceCreationFailed(nil)) }
        self.device = device
        self.commandQueue = commandQueue
        self.sharedEvent = sharedEvent
    }

    // --- [CONTRACTS]

    public func loadLibrary(url: URL) throws(DomainError<MetalOracleReason>) -> any MTLLibrary {
        try DomainError<MetalOracleReason>.catching(subject: url.lastPathComponent, as: { (error: any Error) in .compilationFailed(error as NSError) }) { try device.makeLibrary(URL: url) }
    }

    public func verifySwiftUIShader(_ shader: Shader, usage: Shader.UsageType) async throws(DomainError<MetalOracleReason>) {
        try await DomainError<MetalOracleReason>.catching(subject: "SwiftUI shader", as: { (error: any Error) in .compilationFailed(error as NSError) }) { try await shader.compile(as: usage) }
    }

    public func reflectComputeBindings(in library: any MTLLibrary, functionName: String) throws(DomainError<MetalOracleReason>) -> [any MTLBinding] {
        guard library.functionNames.contains(functionName) else { throw .init(subject: functionName, reason: .functionNotFound) }
        let compiler: any MTL4Compiler = try makeCompiler()
        let pipeline: any MTLComputePipelineState = try DomainError<MetalOracleReason>.catching(subject: functionName, as: { (error: any Error) in .compilationFailed(error as NSError) }) {
            try compiler.makeComputePipelineState(
                descriptor: Self.computePipelineDescriptor(in: library, functionName: functionName, reflection: [.bindingInfo, .bufferTypeInfo]), compilerTaskOptions: nil)
        }
        guard let bindings = pipeline.reflection?.bindings else { throw .init(subject: functionName, reason: .reflectionUnavailable) }
        return bindings
    }

    public static func verifyStructLayout<T>(_: T.Type, against contract: BufferBindingContract, expectedOffsets: [String: Int]) throws(DomainError<MetalOracleReason>) {
        let swiftStride: Int = MemoryLayout<T>.stride
        guard contract.dataSize == swiftStride else { throw .init(subject: contract.name, reason: .layoutMismatch("Metal size \(contract.dataSize) != Swift stride \(swiftStride)")) }
        for (memberName, expectedOffset) in expectedOffsets {
            guard let actualOffset = contract.memberOffsets[memberName] else { throw .init(subject: contract.name, reason: .layoutMismatch("missing Metal member \(memberName)")) }
            guard actualOffset == expectedOffset else { throw .init(subject: "\(contract.name).\(memberName)", reason: .layoutMismatch("Metal offset \(actualOffset) != expected \(expectedOffset)")) }
        }
    }

    // --- [EXECUTION]

    public func makeBuffer<T: BitwiseCopyable>(copying value: T) throws(DomainError<MetalOracleReason>) -> any MTLBuffer {
        let length: Int = MemoryLayout<T>.stride
        guard let buffer = device.makeBuffer(length: length, options: .storageModeShared) else { throw .init(subject: "MTLBuffer (\(length) bytes)", reason: .resourceCreationFailed(nil)) }
        withUnsafeBytes(of: value) { source in if let base = source.baseAddress { unsafe buffer.contents().copyMemory(from: base, byteCount: source.count) } }
        return buffer
    }

    public func makeTexture(
        width: Int, height: Int, pixelFormat: MTLPixelFormat = .rgba8Unorm, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget]
    ) throws(DomainError<MetalOracleReason>) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = usage
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw .init(subject: "MTLTexture (\(width)x\(height))", reason: .resourceCreationFailed(nil)) }
        return texture
    }

    public func makeTexture<Texel: BitwiseCopyable>(
        width: Int, height: Int, pixelFormat: MTLPixelFormat = .rgba8Unorm, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget], texel: (_ x: Int, _ y: Int) -> Texel
    ) throws(DomainError<MetalOracleReason>) -> any MTLTexture {
        let texture = try makeTexture(width: width, height: height, pixelFormat: pixelFormat, usage: usage)
        Self.upload((0..<(width * height)).map { index in texel(index % width, index / width) }, to: texture, region: MTLRegionMake2D(0, 0, width, height))
        return texture
    }

    public static func upload<Texel: BitwiseCopyable>(_ texels: [Texel], to texture: any MTLTexture, region: MTLRegion, mipmapLevel: Int = 0) {
        precondition(texels.count >= region.size.width * region.size.height, "\(texels.count) texels leave part of a \(region.size.width)x\(region.size.height) region unwritten")
        texels.withUnsafeBytes { source in
            if let base = source.baseAddress { unsafe texture.replace(region: region, mipmapLevel: mipmapLevel, withBytes: base, bytesPerRow: region.size.width * MemoryLayout<Texel>.stride) }
        }
    }

    public func runCompute(
        library: any MTLLibrary, functionName: String, gridSize: MTLSize, threadgroupSize: MTLSize, residentAllocations: [any MTLAllocation] = [], maxBufferBindings: Int = 8,
        maxTextureBindings: Int = 4, configure: (any MTL4ArgumentTable) -> Void
    ) async throws(DomainError<MetalOracleReason>) {
        guard library.functionNames.contains(functionName) else { throw .init(subject: functionName, reason: .functionNotFound) }
        let compiler: any MTL4Compiler = try makeCompiler()
        let pipeline: any MTLComputePipelineState = try await DomainError<MetalOracleReason>.catching(subject: functionName, as: { (error: any Error) in .compilationFailed(error as NSError) }) {
            try await compiler.makeComputePipelineState(descriptor: Self.computePipelineDescriptor(in: library, functionName: functionName), compilerTaskOptions: nil)
        }

        let tableDescriptor = MTL4ArgumentTableDescriptor()
        tableDescriptor.maxBufferBindCount = maxBufferBindings
        tableDescriptor.maxTextureBindCount = maxTextureBindings
        let argumentTable: any MTL4ArgumentTable = try DomainError<MetalOracleReason>.catching(subject: "MTL4ArgumentTable", as: { (error: any Error) in .resourceCreationFailed(error as NSError) }) {
            try device.makeArgumentTable(descriptor: tableDescriptor)
        }
        configure(argumentTable)

        let residencyDescriptor = MTLResidencySetDescriptor()
        residencyDescriptor.initialCapacity = residentAllocations.count
        let residencySet: any MTLResidencySet = try DomainError<MetalOracleReason>.catching(subject: "MTLResidencySet", as: { (error: any Error) in .resourceCreationFailed(error as NSError) }) {
            try device.makeResidencySet(descriptor: residencyDescriptor)
        }
        if !residentAllocations.isEmpty { residencySet.addAllocations(residentAllocations) }
        residencySet.commit()

        guard let allocator = device.makeCommandAllocator() else { throw .init(subject: "MTL4CommandAllocator", reason: .resourceCreationFailed(nil)) }
        guard let commandBuffer = device.makeCommandBuffer() else { throw .init(subject: "MTL4CommandBuffer", reason: .resourceCreationFailed(nil)) }
        commandBuffer.beginCommandBuffer(allocator: allocator)
        commandBuffer.useResidencySets([residencySet])
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { throw .init(subject: "MTL4ComputeCommandEncoder", reason: .resourceCreationFailed(nil)) }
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
        await withCheckedContinuation { continuation in sharedEvent.notify(listener, atValue: signalTarget) { _, _ in continuation.resume() } }
        _ = residencySet
    }

    // --- [PARITY]

    public static func readTexels<Component: BitwiseCopyable & ExpressibleByIntegerLiteral>(from texture: any MTLTexture, region: MTLRegion? = nil, as _: Component.Type = UInt8.self) -> [Component] {
        let region = region ?? MTLRegionMake2D(0, 0, texture.width, texture.height)
        let componentsPerRow: Int = region.size.width * 4
        var output = [Component](repeating: 0, count: componentsPerRow * region.size.height)
        output.withUnsafeMutableBytes { destination in
            if let base = destination.baseAddress { unsafe texture.getBytes(base, bytesPerRow: componentsPerRow * MemoryLayout<Component>.stride, from: region, mipmapLevel: 0) }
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

    private func makeCompiler() throws(DomainError<MetalOracleReason>) -> any MTL4Compiler {
        try DomainError<MetalOracleReason>.catching(subject: "MTL4Compiler", as: { (error: any Error) in .resourceCreationFailed(error as NSError) }) {
            try device.makeCompiler(descriptor: MTL4CompilerDescriptor())
        }
    }

    private static func computePipelineDescriptor(in library: any MTLLibrary, functionName: String, reflection: MTL4ShaderReflection = []) -> sending MTL4ComputePipelineDescriptor {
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
