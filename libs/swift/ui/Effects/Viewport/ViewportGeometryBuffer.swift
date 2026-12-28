internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct ViewportGeometryBuffer<Element: BitwiseCopyable & Sendable>: Sendable {
    public let buffer: any MTLBuffer
    public let count: Int

    public init?(buffer: any MTLBuffer, count: Int) {
        switch count {
        case 0...min(buffer.length / MemoryLayout<Element>.stride, Int(UInt32.max / 16)):
            self.buffer = buffer
            self.count = count
        default: return nil
        }
    }

    public init(_ elements: [Element], device: any MTLDevice) throws(RenderingError) {
        let maximum = Int(UInt32.max / 16)
        try RenderingError.require(elements.count <= maximum, .capacity(elements.count, limit: maximum))
        buffer = try device.buffer(copying: elements.span)
        count = elements.count
    }
}

public struct ViewportGaussian: BitwiseCopyable, Sendable {
    public struct Harmonic: BitwiseCopyable, Sendable {
        private let red: Float16
        private let green: Float16
        private let blue: Float16

        public init(_ color: SIMD3<Float>) { (red, green, blue) = (Float16(color.x), Float16(color.y), Float16(color.z)) }
    }

    private let record: shader_splat

    public init(center: SIMD3<Float>, opacity: Float, covarianceAxes: simd_float3x3) {
        let (first, second, third) = covarianceAxes.columns
        record = shader_splat(center: packed_float3(center), opacity: min(max(0, opacity), 1), axes: (packed_float3(first), packed_float3(second), packed_float3(third)))
    }
}
