@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
internal import ShadingLayout
internal import simd

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLDevice {
    public func toneTable(from cool: SIMD3<Float>, to warm: SIMD3<Float>, columns: Int = 64) throws(RenderingError) -> any MTLTexture {
        try RenderingError.require((2...maximumTexture2DExtent).contains(columns) && [cool, warm].allSatisfy { color in color.isFinite && color.min() >= 0 }, .parameters)
        let ends = [cool, warm].map { color in SIMD3<Float>(shading_rgb_to_oklab(packed_float3(color))) }
        let texels = (0..<columns).map { column -> SIMD4<Float16> in
            let share = Float(column) / Float(columns - 1)
            let color = SIMD3<Float>(shading_oklab_to_rgb(packed_float3(simd_mix(ends[0], ends[1], SIMD3(repeating: share)))))
            return SIMD4<Float16>(SIMD4(simd_max(color, .zero), 1))
        }
        try RenderingError.require(texels.allSatisfy(\.isFinite), .parameters)
        return try texture(copying: texels.span, width: columns, height: 1, format: .rgba16Float, label: "Viewport.Tones")
    }
}
