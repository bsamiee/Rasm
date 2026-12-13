internal import Rendering
@unsafe @preconcurrency internal import Metal
internal import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

struct VisualShaderParameters {
    static let destinationColorProbes = [Color(.sRGBLinear, white: 0.25), Color(.sRGBLinear, red: 1, green: 0, blue: 0)]
    static let destinationColorArguments = destinationColorProbes.map(Shader.Argument.color)

    let values: [SIMD4<Float>]

    init(_ values: [SIMD4<Float>]) { self.values = values }

    func shader(_ function: String, arguments: [Shader.Argument] = []) -> Shader {
        Shader(
            function: ShaderFunction(library: EffectLibrary.shaderLibrary, name: function),
            arguments: [.boundingRect, .floatArray(values.flatMap { value in [value.x, value.y, value.z, value.w] })] + arguments)
    }

    func encode(_ function: String, output: any MTLTexture, into graph: inout PassGraph, inputs: [any MTLTexture] = [], depth: Int = 1) throws(MetalPipelineError) {
        let target = output.textureType == .type2D || output.textureType == .type2DArray
        let writable = output.device === graph.commandQueue.device && (output.usage.isEmpty || output.usage.contains(.shaderWrite))
        let readable = inputs.allSatisfy { input in input.device === output.device && (input.usage.isEmpty || input.usage.contains(.shaderRead)) }
        try PassGraph.require(
            target && writable && readable && depth > 0 && depth <= output.arrayLength, subject: function,
            message: "The dispatch needs writable 2D destinations and distinct readable inputs on the command-queue device")
        let parameters = try graph.scratch.allocate(values.span).binding
        let dispatch = ProceduralDispatch(
            function, textures: [output] + inputs, buffers: [parameters], reads: inputs, writes: [output], grid: MTLSize(width: output.width, height: output.height, depth: depth))
        try ProceduralDispatch.encode([dispatch], into: &graph)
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
        case .r8Unorm_srgb, .rg8Unorm_srgb, .bgra8Unorm_srgb, .rgba8Unorm_srgb, .bgra10_xr_srgb, .bgr10_xr_srgb, .bc1_rgba_srgb, .bc2_rgba_srgb, .bc3_rgba_srgb, .bc7_rgbaUnorm_srgb, .eac_rgba8_srgb,
            .etc2_rgb8_srgb, .etc2_rgb8a1_srgb, .astc_4x4_srgb, .astc_5x4_srgb, .astc_5x5_srgb, .astc_6x5_srgb, .astc_6x6_srgb, .astc_8x5_srgb, .astc_8x6_srgb, .astc_8x8_srgb, .astc_10x5_srgb,
            .astc_10x6_srgb, .astc_10x8_srgb, .astc_10x10_srgb, .astc_12x10_srgb, .astc_12x12_srgb:
            true
        default: false
        }
    }
}
