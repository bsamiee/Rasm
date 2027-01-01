internal import Encoding
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
internal import ShadingLayout
internal import simd

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLDevice {
    func vectors(_ points: some Sequence<SIMD3<Float>>, count: Int, label: String) throws(RenderingError) -> any MTLBuffer {
        try buffer(writing: count, as: packed_float3.self, label: label) { output throws(RenderingError) in
            try points.forEach { point throws(RenderingError) in
                try RenderingError.require(point.isFinite, .parameters)
                output.append(packed_float3(point))
            }
        }
    }

    public func toneTable(columns: Int, rows: Int, sampling straight: (SIMD2<Float>) throws(RenderingError) -> SIMD4<Float>) throws(RenderingError) -> any MTLTexture {
        try RenderingError.require(min(columns, rows) > 0 && max(columns, rows) <= maximumTexture2DExtent, .parameters)
        let last = SIMD2(Float(max(columns - 1, 1)), Float(max(rows - 1, 1)))
        let descriptor = MTLTextureDescriptor.plane(.rgba16Float, over: SIMD2(columns, rows), usage: .shaderRead)
        descriptor.storageMode = .shared
        let table = try texture(descriptor, label: "Viewport.Tones")
        try withTemporaryAllocation(of: SIMD4<Float16>.self, capacity: columns) { texels throws(RenderingError) in
            try (0..<rows).forEach { row throws(RenderingError) in
                texels.removeAll()
                try (0..<columns).forEach { column throws(RenderingError) in
                    let color = try straight(SIMD2(Float(column), Float(row)) / last)
                    let texel = SIMD4<Float16>(SIMD4(simd_make_float3(color) * color.w, color.w))
                    try RenderingError.require((0...1).contains(color.w) && texel.isFinite, .parameters)
                    texels.append(texel)
                }
                try table.replace(texels: texels.span, in: MTLRegionMake2D(0, row, columns, 1))
            }
        }
        return table
    }

    public func toneTable(from cool: SIMD3<Float>, to warm: SIMD3<Float>, columns: Int = 64) throws(RenderingError) -> any MTLTexture {
        try RenderingError.require(columns >= 2 && cool.isFinite && warm.isFinite && min(cool.min(), warm.min()) >= 0, .parameters)
        let start = SIMD3<Float>(shading_rgb_to_oklab(packed_float3(cool)))
        let end = SIMD3<Float>(shading_rgb_to_oklab(packed_float3(warm)))
        return try toneTable(columns: columns, rows: 1) { place in
            let color = shading_oklab_to_rgb(packed_float3(simd_mix(start, end, SIMD3(repeating: place.x))))
            return SIMD4(simd_max(SIMD3<Float>(color), .zero), 1)
        }
    }
}
