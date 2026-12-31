internal import Darwin
public import Effects
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
internal import ShadingLayout
internal import simd

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ColorScale {
    public static func reflectionLines(
        _ cycles: Float = 12, softness: Float = 0.12, dark: EffectColor = .light(SIMD4(0.08, 0.08, 0.08, 1)), light: EffectColor = .light(SIMD4(0.95, 0.95, 0.95, 1))
    ) -> Self {
        let turns: Float = cycles.isNaN ? 12 : min(max(cycles, 1), Float(field_rows_limit / 16))
        let fade: Float = softness.isNaN ? 0.12 : min(max(softness, 0), 0.25)
        let last = Int(2 * turns)
        let stops = (-last...last).reversed().flatMap { edge -> [Stop] in
            let middle = Float(edge) / 2
            let sides: [(phase: Float, stripe: Int)] = [(middle + fade, edge), (middle - fade, edge - 1)]
            return sides.map { side in
                let height: Float = min(max(side.phase / turns, -1), 1)
                return Stop(share: acos(height) / .pi, color: side.stripe.isMultiple(of: 2) ? dark : light)
            }
        }
        return Self(scale: shading_value_scale(from: 0, to: .pi), stops: stops, blend: .linear)
    }
}

extension MTLDevice {
    public func toneTable(from cool: SIMD3<Float>, to warm: SIMD3<Float>, columns: Int = 64) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: max(2, columns), height: 1, mipmapped: false)
        (descriptor.usage, descriptor.storageMode) = (.shaderRead, .shared)
        let table = try texture(descriptor, label: "Viewport.Tones")
        let ends = [cool, warm].map { color in SIMD3<Float>(shading_rgb_to_oklab(packed_float3(color))) }
        let texels = (0..<table.width).map { column -> SIMD4<Float16> in
            let share = Float(column) / Float(table.width - 1)
            let color = SIMD3<Float>(shading_oklab_to_rgb(packed_float3(simd_mix(ends[0], ends[1], SIMD3(repeating: share)))))
            return SIMD4<Float16>(SIMD4(simd_max(color, .zero), 1))
        }
        try RenderingError.require([cool, warm].allSatisfy(\.isFinite) && texels.allSatisfy(\.isFinite), .parameters)
        unsafe table.replace(region: MTLRegionMake2D(0, 0, table.width, 1), mipmapLevel: 0, withBytes: texels, bytesPerRow: table.width * MemoryLayout<SIMD4<Float16>>.stride)
        return table
    }
}
