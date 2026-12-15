package import Encoding
package import Foundation
package import Metal
internal import MetalFX
package import SwiftUI
internal import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

package struct BufferBindingContract: Equatable, Sendable {
    package let name: String
    package let index: Int
    package let dataSize: Int
    package let memberOffsets: [String: Int]

    package init(name: String, index: Int, dataSize: Int, memberOffsets: [String: Int]) {
        self.name = name
        self.index = index
        self.dataSize = dataSize
        self.memberOffsets = memberOffsets
    }

    package init(in bindings: [any MTLBinding], index: Int) throws(MetalOracleError) {
        let binding: any MTLBufferBinding =
            switch bindings.first(where: { binding in binding.type == .buffer && binding.index == index }) as? any MTLBufferBinding {
            case let binding?: binding
            case nil: throw MetalOracleError(.bufferBindingMissing(index: index))
            }
        let structType = binding.bufferStructType ?? binding.bufferPointerType?.elementStructType()
        self.init(
            name: binding.name, index: binding.index, dataSize: binding.bufferPointerType?.dataSize ?? binding.bufferDataSize,
            memberOffsets: Dictionary(uniqueKeysWithValues: (structType?.members ?? []).map { member in (member.name, member.offset) }))
    }
}

package struct TexelParityResult: Equatable, Sendable {
    package let maxAbsoluteDifference: Float
    package let mismatchedCount: Int
    package let totalComponents: Int

    package var isExactWithinTolerance: Bool { mismatchedCount == 0 }
}

package enum MetalCapability: Hashable, Sendable, ErrorFactFormattable {
    package enum Effect: Hashable, Sendable { case spatialScaler, temporalScaler, temporalDenoisedScaler, frameInterpolator }

    case family(MTLGPUFamily)
    case textureSampleCount(Int)
    case vertexAmplification(Int)
    case counterSampling(MTLCounterSamplingPoint)
    case metalFX(Effect)
    case raytracing, raytracingFromRender, functionPointers, functionPointersFromRender, dynamicLibraries, renderDynamicLibraries, placementSparse, primitiveMotionBlur
    case barycentricCoordinates, pullModelInterpolation, textureLODQuery, bcTextureCompression, floatFiltering32Bit, msaa32Bit

    static let appleFamilies: [MTLGPUFamily] = [.apple11, .apple10, .apple9, .apple8, .apple7, .apple6, .apple5, .apple4, .apple3, .apple2, .apple1]

    package func isHeld(by device: any MTLDevice) -> Bool {
        switch self {
        case .family(let family): device.supportsFamily(family)
        case .textureSampleCount(let count): device.supportsTextureSampleCount(count)
        case .vertexAmplification(let count): device.supportsVertexAmplificationCount(count)
        case .counterSampling(let point): device.supportsCounterSampling(point)
        case .metalFX(.spatialScaler): MTLFXSpatialScalerDescriptor.supportsMetal4FX(device)
        case .metalFX(.temporalScaler): MTLFXTemporalScalerDescriptor.supportsMetal4FX(device)
        case .metalFX(.temporalDenoisedScaler): MTLFXTemporalDenoisedScalerDescriptor.supportsMetal4FX(device)
        case .metalFX(.frameInterpolator): MTLFXFrameInterpolatorDescriptor.supportsMetal4FX(device)
        case .raytracing: device.supportsRaytracing
        case .raytracingFromRender: device.supportsRaytracingFromRender
        case .functionPointers: device.supportsFunctionPointers
        case .functionPointersFromRender: device.supportsFunctionPointersFromRender
        case .dynamicLibraries: device.supportsDynamicLibraries
        case .renderDynamicLibraries: device.supportsRenderDynamicLibraries
        case .placementSparse: device.supportsPlacementSparse
        case .primitiveMotionBlur: device.supportsPrimitiveMotionBlur
        case .barycentricCoordinates: device.supportsShaderBarycentricCoordinates
        case .pullModelInterpolation: device.supportsPullModelInterpolation
        case .textureLODQuery: device.supportsQueryTextureLOD
        case .bcTextureCompression: device.supportsBCTextureCompression
        case .floatFiltering32Bit: device.supports32BitFloatFiltering
        case .msaa32Bit: device.supports32BitMSAA
        }
    }

    package func formattedFact() -> String? {
        switch self {
        case .family(.metal3): "Metal 3 GPU family"
        case .family(.metal4): "Metal 4 GPU family"
        case .family(let family): Self.appleFamilies.firstIndex(of: family).map { index in "Apple \(Self.appleFamilies.count - index) GPU family" } ?? "GPU family \(family.rawValue)"
        case .textureSampleCount(let count): "\(count)-sample textures"
        case .vertexAmplification(let count): "vertex amplification by \(count)"
        case .counterSampling(.atStageBoundary): "counter sampling at stage boundaries"
        case .counterSampling(.atDrawBoundary): "counter sampling at draw boundaries"
        case .counterSampling(.atDispatchBoundary): "counter sampling at dispatch boundaries"
        case .counterSampling(.atTileDispatchBoundary): "counter sampling at tile dispatch boundaries"
        case .counterSampling(.atBlitBoundary): "counter sampling at blit boundaries"
        case .counterSampling(let point): "counter sampling point \(point.rawValue)"
        case .metalFX(.spatialScaler): "MetalFX spatial scaling"
        case .metalFX(.temporalScaler): "MetalFX temporal scaling"
        case .metalFX(.temporalDenoisedScaler): "MetalFX temporal denoised scaling"
        case .metalFX(.frameInterpolator): "MetalFX frame interpolation"
        case .raytracing: "ray tracing"
        case .raytracingFromRender: "ray tracing from render stages"
        case .functionPointers: "function pointers"
        case .functionPointersFromRender: "function pointers from render stages"
        case .dynamicLibraries: "dynamic libraries"
        case .renderDynamicLibraries: "render dynamic libraries"
        case .placementSparse: "placement sparse resources"
        case .primitiveMotionBlur: "primitive motion blur"
        case .barycentricCoordinates: "shader barycentric coordinates"
        case .pullModelInterpolation: "pull-model interpolation"
        case .textureLODQuery: "texture LOD queries"
        case .bcTextureCompression: "BC texture compression"
        case .floatFiltering32Bit: "32-bit float filtering"
        case .msaa32Bit: "32-bit MSAA"
        }
    }
}

package struct MetalRequirement: Hashable, Sendable {
    @TaskLocal package static var selected: (any MTLDevice)?
    package static let metal4 = Self([.family(.metal4)])

    package let capabilities: [MetalCapability]

    package init(_ capabilities: [MetalCapability]) { self.capabilities = capabilities }

    package var selection: Result<any MTLDevice, MetalOracleError> {
        let ranked = MTLCopyAllDevices().sorted { first, second in Self.rank(of: first) < Self.rank(of: second) } + [MTLCreateSystemDefaultDevice()].compactMap(\.self)
        let shortfalls = ranked.map { device in (device: device, absent: missing(on: device)) }
        return switch (shortfalls.first(where: \.absent.isEmpty), shortfalls.min { first, second in first.absent.count < second.absent.count }) {
        case (let held?, _): .success(held.device)
        case (nil, let nearest?): .failure(MetalOracleError(.deviceUnavailable(nearest.device.name, nearest.absent)))
        case (nil, nil): .failure(MetalOracleError(.deviceUnavailable(nil, capabilities)))
        }
    }

    package func missing(on device: any MTLDevice) -> [MetalCapability] { capabilities.filter { capability in !capability.isHeld(by: device) } }

    package func admitting(_ device: any MTLDevice) throws(MetalOracleError) -> any MTLDevice {
        switch missing(on: device) {
        case let absent where absent.isEmpty: device
        case let absent: throw MetalOracleError(.deviceUnavailable(device.name, absent))
        }
    }

    private static func rank(of device: any MTLDevice) -> Int { MetalCapability.appleFamilies.firstIndex { family in device.supportsFamily(family) } ?? MetalCapability.appleFamilies.count }
}

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage package struct MetalOracleError: DomainError {
    package enum Resource: Equatable, Sendable {
        case commandQueue, sharedEvent, commandAllocator, commandBuffer, computeEncoder, compiler, argumentTable, residencySet
        case buffer(length: Int)
        case texture(width: Int, height: Int)
    }

    @ErrorReason package enum Reason {
        case deviceUnavailable(String?, [MetalCapability])
        case resourceCreationFailed(Resource, NSError?)
        case functionNotFound(String)
        case compilationFailed(String?, NSError)
        case bufferBindingMissing(index: Int)
        case reflectionUnavailable(function: String)
        case offsetMismatch(contract: String, member: String, metal: Int, expected: Int)
        case memberMissing(contract: String, member: String)
        case strideMismatch(contract: String, metal: Int, swift: Int)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package final class MetalOracleHarness: Sendable {
    // --- [STATE]

    package let device: any MTLDevice
    package let commandQueue: any MTL4CommandQueue
    package let sharedEvent: any MTLSharedEvent
    private let nextSignalValue = Mutex<UInt64>(0)

    package convenience init() throws(MetalOracleError) {
        let device: any MTLDevice =
            switch MetalRequirement.selected {
            case let device?: device
            case nil: try MetalRequirement.metal4.selection.get()
            }
        try self.init(device: device)
    }

    package init(device: any MTLDevice) throws(MetalOracleError) {
        self.device = try MetalRequirement.metal4.admitting(device)
        commandQueue = try Self.requiredResource(device.makeMTL4CommandQueue(), .commandQueue)
        sharedEvent = try Self.requiredResource(device.makeSharedEvent(), .sharedEvent)
    }

    // --- [CONTRACTS]

    package func loadLibrary(url: URL) throws(MetalOracleError) -> any MTLLibrary {
        try MetalOracleError.catching(as: { (error: any Error) in .compilationFailed(nil, error as NSError) }, { try device.makeLibrary(URL: url) })
    }

    package func verifySwiftUIShader(_ shader: Shader, usage: Shader.UsageType) async throws(MetalOracleError) {
        try await MetalOracleError.catching(as: { (error: any Error) in .compilationFailed(nil, error as NSError) }, { try await shader.compile(as: usage) })
    }

    package func reflectComputeBindings(in library: any MTLLibrary, functionName: String) async throws(MetalOracleError) -> [any MTLBinding] {
        let pipeline = try await computePipeline(in: library, functionName: functionName, reflection: [.bindingInfo, .bufferTypeInfo])
        switch pipeline.reflection?.bindings {
        case let bindings?: return bindings
        case nil: throw .init(.reflectionUnavailable(function: functionName))
        }
    }

    package static func verifyStructLayout<T>(_: T.Type, against contract: BufferBindingContract, expectedOffsets: [String: Int]) throws(MetalOracleError) {
        let swiftStride: Int = MemoryLayout<T>.stride
        switch contract.dataSize {
        case swiftStride:
            let mismatch = expectedOffsets.lazy.compactMap { memberName, expectedOffset -> MetalOracleError? in
                switch contract.memberOffsets[memberName] {
                case let actualOffset? where actualOffset == expectedOffset: nil
                case let actualOffset?: .init(.offsetMismatch(contract: contract.name, member: memberName, metal: actualOffset, expected: expectedOffset))
                case nil: .init(.memberMissing(contract: contract.name, member: memberName))
                }
            }.first
            switch mismatch {
            case let mismatch?: throw mismatch
            case nil: return
            }
        default: throw .init(.strideMismatch(contract: contract.name, metal: contract.dataSize, swift: swiftStride))
        }
    }

    // --- [EXECUTION]

    package func makeBuffer<T: BitwiseCopyable>(copying value: T) throws(MetalOracleError) -> any MTLBuffer {
        let length: Int = MemoryLayout<T>.stride
        let buffer = try Self.requiredResource(device.makeBuffer(length: length, options: .storageModeShared), .buffer(length: length))
        withUnsafeBytes(of: value) { source in _ = unsafe source.baseAddress.map { base in unsafe buffer.contents().copyMemory(from: base, byteCount: source.count) } }
        return buffer
    }

    package func makeBuffer<Element: BitwiseCopyable>(of _: Element.Type, count: Int, options: MTLResourceOptions = .storageModePrivate) throws(MetalOracleError) -> any MTLBuffer {
        let length = MemoryLayout<Element>.stride * count
        return try Self.requiredResource(device.makeBuffer(length: length, options: options), .buffer(length: length))
    }

    package func makeTexture(
        width: Int, height: Int, pixelFormat: MTLPixelFormat = .rgba8Unorm, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget]
    ) throws(MetalOracleError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = usage
        return try Self.requiredResource(device.makeTexture(descriptor: descriptor), .texture(width: width, height: height))
    }

    package func makeTexture<Texel: BitwiseCopyable>(
        width: Int, height: Int, pixelFormat: MTLPixelFormat = .rgba8Unorm, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget], texel: (_ x: Int, _ y: Int) -> Texel
    ) throws(MetalOracleError) -> any MTLTexture {
        let texture = try makeTexture(width: width, height: height, pixelFormat: pixelFormat, usage: usage)
        Self.upload((0..<(width * height)).map { index in texel(index % width, index / width) }, to: texture, region: MTLRegionMake2D(0, 0, width, height))
        return texture
    }

    package static func upload<Texel: BitwiseCopyable>(_ texels: [Texel], to texture: any MTLTexture, region: MTLRegion, mipmapLevel: Int = 0) {
        precondition(texels.count >= region.size.width * region.size.height, "\(texels.count) texels leave part of a \(region.size.width)x\(region.size.height) region unwritten")
        texels.withUnsafeBytes { source in
            _ = unsafe source.baseAddress.map { base in unsafe texture.replace(region: region, mipmapLevel: mipmapLevel, withBytes: base, bytesPerRow: region.size.width * MemoryLayout<Texel>.stride) }
        }
    }

    package func runCompute(
        library: any MTLLibrary, functionName: String, gridSize: MTLSize, threadgroupSize: MTLSize, residentAllocations: [any MTLAllocation] = [], maxBufferBindings: Int = 8,
        maxTextureBindings: Int = 4, configure: (any MTL4ArgumentTable) -> Void
    ) async throws(MetalOracleError) {
        let pipeline = try await computePipeline(in: library, functionName: functionName)
        let tableDescriptor = MTL4ArgumentTableDescriptor()
        tableDescriptor.maxBufferBindCount = maxBufferBindings
        tableDescriptor.maxTextureBindCount = maxTextureBindings
        let argumentTable: any MTL4ArgumentTable = try MetalOracleError.catching(
            as: { (error: any Error) in .resourceCreationFailed(.argumentTable, error as NSError) }, { try device.makeArgumentTable(descriptor: tableDescriptor) })
        configure(argumentTable)

        let residencyDescriptor = MTLResidencySetDescriptor()
        residencyDescriptor.initialCapacity = residentAllocations.count
        let residencySet: any MTLResidencySet = try MetalOracleError.catching(
            as: { (error: any Error) in .resourceCreationFailed(.residencySet, error as NSError) }, { try device.makeResidencySet(descriptor: residencyDescriptor) })
        residencySet.addAllocations(residentAllocations)
        residencySet.commit()

        let allocator = try Self.requiredResource(device.makeCommandAllocator(), .commandAllocator)
        let commandBuffer = try Self.requiredResource(device.makeCommandBuffer(), .commandBuffer)
        commandBuffer.beginCommandBuffer(allocator: allocator)
        commandBuffer.useResidencySets([residencySet])
        let encoder = try Self.requiredResource(commandBuffer.makeComputeCommandEncoder(), .computeEncoder)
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

    package static func readTexels<Component: BitwiseCopyable & ExpressibleByIntegerLiteral>(from texture: any MTLTexture, region: MTLRegion? = nil, as _: Component.Type = UInt8.self) -> [Component] {
        let region = region ?? MTLRegionMake2D(0, 0, texture.width, texture.height)
        let componentsPerRow: Int = region.size.width * 4
        var output = [Component](repeating: 0, count: componentsPerRow * region.size.height)
        output.withUnsafeMutableBytes { destination in
            _ = unsafe destination.baseAddress.map { base in unsafe texture.getBytes(base, bytesPerRow: componentsPerRow * MemoryLayout<Component>.stride, from: region, mipmapLevel: 0) }
        }
        return output
    }

    package static func compareRGBA8(_ actual: [UInt8], expected: [UInt8], tolerance: UInt8 = 1) -> TexelParityResult {
        let summary: (maxDiff: UInt8, mismatches: Int) = zip(actual, expected).reduce((maxDiff: UInt8(0), mismatches: 0)) { state, pair in
            let diff: UInt8 = pair.0 >= pair.1 ? pair.0 - pair.1 : pair.1 - pair.0
            return (max(state.maxDiff, diff), state.mismatches + (diff > tolerance ? 1 : 0))
        }
        return TexelParityResult(
            maxAbsoluteDifference: Float(summary.maxDiff) / 255.0, mismatchedCount: summary.mismatches + abs(actual.count - expected.count), totalComponents: max(actual.count, expected.count))
    }

    package static func compareFloat(_ actual: [Float], expected: [Float], tolerance: Float = 2e-3) -> TexelParityResult {
        let summary: (maxDiff: Float, mismatches: Int) = zip(actual, expected).reduce((maxDiff: Float(0), mismatches: 0)) { state, pair in
            let diff: Float = abs(pair.0 - pair.1)
            return (diff > state.maxDiff ? diff : state.maxDiff, state.mismatches + (diff.isNaN || diff > tolerance ? 1 : 0))
        }
        return TexelParityResult(maxAbsoluteDifference: summary.maxDiff, mismatchedCount: summary.mismatches + abs(actual.count - expected.count), totalComponents: max(actual.count, expected.count))
    }

    // --- [PIPELINE]

    private static func requiredResource<Resource>(_ resource: Resource?, _ kind: MetalOracleError.Resource) throws(MetalOracleError) -> Resource {
        switch resource {
        case let resource?: resource
        case nil: throw .init(.resourceCreationFailed(kind, nil))
        }
    }

    private func makeCompiler() throws(MetalOracleError) -> any MTL4Compiler {
        try MetalOracleError.catching(as: { (error: any Error) in .resourceCreationFailed(.compiler, error as NSError) }, { try device.makeCompiler(descriptor: MTL4CompilerDescriptor()) })
    }

    private func computePipeline(in library: any MTLLibrary, functionName: String, reflection: MTL4ShaderReflection = []) async throws(MetalOracleError) -> any MTLComputePipelineState {
        let baseDescriptor = MTL4LibraryFunctionDescriptor()
        baseDescriptor.library = library
        baseDescriptor.name =
            switch library.functionNames.first(where: { name in name == functionName }) {
            case let name?: name
            case nil: throw MetalOracleError(.functionNotFound(functionName))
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
        options.shaderValidation = .enabled

        let pipelineDescriptor = MTL4ComputePipelineDescriptor()
        pipelineDescriptor.computeFunctionDescriptor = functionDescriptor
        pipelineDescriptor.options = options
        let compiler = try makeCompiler()
        do { return try await compiler.makeComputePipelineState(descriptor: pipelineDescriptor, compilerTaskOptions: nil) } catch { throw .init(.compilationFailed(functionName, error as NSError)) }
    }
}
