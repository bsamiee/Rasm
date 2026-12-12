internal import Encoding
internal import Rendering
@unsafe @preconcurrency internal import Metal
internal import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

struct VisualShaderParameters {
    static let destinationColorArguments: [Shader.Argument] = [.color(Color(.sRGBLinear, white: 0.25)), .color(Color(.sRGBLinear, red: 1, green: 0, blue: 0))]

    let values: [SIMD4<Float>]

    init(_ values: [SIMD4<Float>]) { self.values = values }

    func shader(_ function: String, arguments: [Shader.Argument] = []) -> Shader {
        Shader(
            function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: function),
            arguments: [.boundingRect, .floatArray(values.flatMap { value in [value.x, value.y, value.z, value.w] })] + arguments)
    }

    func encode(_ function: String, output: any MTLTexture, inputs: [any MTLTexture] = [], depth: Int = 1, into graph: inout PassGraph) throws(DomainError<MetalPipelineReason>) {
        let target = output.textureType == .type2D || output.textureType == .type2DArray
        let writable = output.device === graph.commandQueue.device && (output.usage.isEmpty || output.usage.contains(.shaderWrite))
        let readable = inputs.allSatisfy { input in input !== output && input.device === output.device && (input.usage.isEmpty || input.usage.contains(.shaderRead)) }
        try Self.require(
            target && writable && readable && depth > 0 && depth <= output.arrayLength, function, "The dispatch needs writable 2D destinations and distinct readable inputs on the command-queue device"
        )
        let pipeline = try EffectLibrary.computePipeline(function, device: output.device)
        let address = try graph.scratch.allocate(values.span).gpuAddress
        let table = try graph.argumentTable(buffers: [.address(address)], textures: [output] + inputs)
        let uses = [PassResourceUsage(resource: output, access: .write(stages: .dispatch))] + inputs.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) }
        let grid = MTLSize(width: output.width, height: output.height, depth: depth)
        let width = pipeline.threadExecutionWidth
        let group = MTLSize(width: width, height: min(8, pipeline.maxTotalThreadsPerThreadgroup / width), depth: 1)
        try graph.computePass(label: function, usages: uses) { scope in
            scope.setComputePipelineState(pipeline)
            scope.setArgumentTable(table)
            scope.dispatchThreads(grid, threadsPerThreadgroup: group)
        }
    }

    static func require(_ valid: Bool, _ subject: String, _ reason: String) throws(DomainError<MetalPipelineReason>) {
        switch valid {
        case true: ()
        case false: throw .init(subject: subject, reason: .invalidPassUsage(reason))
        }
    }
}

extension SIMD4 where Scalar == Float {
    internal static func visualControl(_ kind: UInt8, seed: UInt32, time: Double) -> Self { Self(Float(kind), Float(UInt16(truncatingIfNeeded: seed)), Float(seed >> 16), Float(time)) }
}

extension PixelColorSpace {
    var shaderEncoding: Float {
        switch self {
        case .extendedLinearSRGB: 0
        case .extendedLinearDisplayP3: 1
        case .displayP3: 2
        case .extendedSRGB, .sRGB: 3
        }
    }

    func textureEncoding(_ format: MTLPixelFormat) -> Float { format.appliesSRGBTransfer ? (self == .displayP3 || self == .extendedLinearDisplayP3 ? 1 : 0) : shaderEncoding }
}

extension MTLPixelFormat {
    var appliesSRGBTransfer: Bool {
        switch self {
        case .r8Unorm_srgb, .rg8Unorm_srgb, .bgra8Unorm_srgb, .rgba8Unorm_srgb, .bgra10_xr_srgb, .bgr10_xr_srgb: true
        default: false
        }
    }
}
