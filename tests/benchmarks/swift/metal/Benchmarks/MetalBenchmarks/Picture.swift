internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

internal struct Claim: Sendable {
    internal let quantity: String
    internal let value: Float
    internal let range: ClosedRange<Float>

    internal init(_ quantity: String, _ value: Float, in range: ClosedRange<Float>) { (self.quantity, self.value, self.range) = (quantity, value, range) }

    internal var holds: Bool { range.contains(value) }
}

internal struct Picture: Sendable {
    internal let texels: Raster<SIMD4<Float>>

    internal init(_ texture: any MTLTexture, level: Int = 0) throws(AllocationError) {
        texels =
            switch texture.pixelFormat {
            case .rgba32Float: try texture.raster(.rgba32, level: level)
            case .rgba16Float: try texture.raster(.rgba16, level: level).map { texel in SIMD4<Float>(texel) }
            case .rg32Float: try texture.raster(Texels<SIMD2<Float>>(.rg32Float), level: level).map { texel in SIMD4(texel.x, texel.y, 0, 1) }
            case .rg16Float: try texture.raster(.rg16, level: level).map { texel in SIMD4(Float(texel.x), Float(texel.y), 0, 1) }
            case .r32Float: try texture.raster(.r32, level: level).map { texel in SIMD4(texel, 0, 0, 1) }
            case .r16Float: try texture.raster(.r16, level: level).map { texel in SIMD4(Float(texel), 0, 0, 1) }
            default: throw .unreadable(texture.pixelFormat, as: .rgba32Float, storage: texture.storageMode)
            }
    }

    internal subscript(x: Int, y: Int) -> SIMD4<Float> { texels[x, y] }

    internal subscript(clamping x: Int, y: Int) -> SIMD3<Float> { texels[min(max(x, 0), texels.width - 1), min(max(y, 0), texels.height - 1)].rgb }

    // --- [MEASURES]

    internal func mean(across columns: Range<Int>? = nil, of measure: (SIMD4<Float>) -> SIMD4<Float> = { texel in texel }) -> SIMD4<Float> {
        let columns = columns ?? 0..<texels.width
        let total = (0..<texels.height).reduce(SIMD4<Double>.zero) { total, y in
            let start = y * texels.width
            let row = texels.values[(start + columns.lowerBound)..<(start + columns.upperBound)]
            return total + SIMD4<Double>(row.reduce(SIMD4<Float>.zero) { sum, texel in sum + measure(texel) })
        }
        return SIMD4<Float>(total / Double(columns.count * texels.height))
    }

    internal func share(_ isCounted: (SIMD4<Float>) -> Bool) -> Float { Float(texels.values.count(where: isCounted)) / Float(texels.values.count) }

    internal func share(differingFrom other: Self, by tolerance: Float = 1 / 255) -> Float {
        let differing = zip(texels.values, other.texels.values).count { own, reference in simd_reduce_max(simd_abs(own - reference)) > tolerance }
        return Float(differing) / Float(texels.values.count)
    }

    internal func drawn(on share: ClosedRange<Float>) -> Claim { Claim("share of texels drawn on", self.share { texel in texel.w > 0.004 || texel.x + texel.y + texel.z > 0.004 }, in: share) }

    internal func kept(of source: Self) -> Float {
        let (width, own, whole) = (texels.width, texels.values, source.texels.values)
        let sums = (0..<texels.height).reduce(SIMD2<Double>.zero) { total, y in
            let row = ((y * width)..<((y + 1) * width - 1)).reduce(SIMD2<Float>.zero) { sum, index in
                let (step, stated) = (own[index + 1] - own[index], whole[index + 1] - whole[index])
                return sum + SIMD2(simd_dot(step, stated), simd_dot(stated, stated))
            }
            return total + SIMD2<Double>(row)
        }
        return Float(sums.x / sums.y)
    }

    internal var light: Float { simd_dot(mean(), SIMD4(1, 1, 1, 0)) / 3 }

    internal var warmth: Float { simd_dot(mean(), SIMD4(1, 0, -1, 0)) }

    internal var balance: Float { mean(across: (texels.width / 2)..<texels.width).x - mean(across: 0..<(texels.width / 2)).x }

    internal var detail: Float {
        let (width, values) = (texels.width, texels.values)
        let total = (0..<(texels.height - 1)).reduce(0.0) { total, y in
            let row = ((y * width)..<((y + 1) * width - 1)).reduce(SIMD4<Float>.zero) { sum, index in
                let across = simd_abs(values[index] - values[index + 1])
                let down = simd_abs(values[index] - values[index + width])
                return sum + across + down
            }
            return total + Double(row.x + row.y + row.z)
        }
        return Float(total / Double((width - 1) * (texels.height - 1)))
    }
}

internal struct Readback: Sendable {
    internal let renderer: Renderer

    internal func callAsFunction(_ texture: any MTLTexture) async throws(any Error) -> Picture { try Picture(await shared(texture)) }

    internal func levels(of texture: any MTLTexture) async throws(any Error) -> [Picture] {
        let readable = try await shared(texture)
        return try (0..<texture.mipmapLevelCount).map { level throws(AllocationError) in try Picture(readable, level: level) }
    }

    internal func values<Value: BitwiseCopyable & Sendable>(_: Value.Type, count: Int, from buffer: any MTLBuffer) async throws(any Error) -> [Value] {
        let copy = try renderer.device.output(of: Value.self, count: count)
        _ = try await renderer.run([.copy(from: buffer, to: copy, size: count * MemoryLayout<Value>.stride)])
        return try copy.values(Value.self, count: count)
    }

    private func shared(_ texture: any MTLTexture) async throws(any Error) -> any MTLTexture {
        switch texture.storageMode {
        case .shared, .managed: return texture
        default:
            let descriptor = MTLTextureDescriptor()
            (descriptor.textureType, descriptor.pixelFormat, descriptor.width, descriptor.height) = (texture.textureType, texture.pixelFormat, texture.width, texture.height)
            (descriptor.depth, descriptor.arrayLength, descriptor.mipmapLevelCount) = (texture.depth, texture.arrayLength, texture.mipmapLevelCount)
            (descriptor.storageMode, descriptor.usage) = (.shared, .shaderRead)
            switch texture.device.makeTexture(descriptor: descriptor) {
            case let copy?:
                _ = try await renderer.run([.copy(from: texture, to: copy)])
                return copy
            case nil: throw RenderingError.unavailable(.texture(width: texture.width, height: texture.height))
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SIMD4<Float> { internal var rgb: SIMD3<Float> { SIMD3(x, y, z) } }

extension SIMD3<Float> {
    internal var luminance: Float { simd_dot(self, SIMD3(0.2126, 0.7152, 0.0722)) }
    internal var displayP3Luminance: Float { simd_dot(self, SIMD3(0.228_974_6, 0.691_738_5, 0.079_286_9)) }

    internal func mapped(_ transform: (Float) -> Float) -> Self { Self(transform(x), transform(y), transform(z)) }
}

extension simd_float3x3 {
    internal static let sRGBFromDisplayP3 = Self(rows: [SIMD3(1.224_940_18, -0.224_940_18, 0), SIMD3(-0.042_056_95, 1.042_056_95, 0), SIMD3(-0.019_637_55, -0.078_636_05, 1.098_273_6)])
}

internal func equals(
    within tolerance: Float = 0.004, over share: ClosedRange<Float> = 0.999...1, _ expected: @escaping @Sendable (_ source: Picture, _ x: Int, _ y: Int) -> SIMD3<Float>
) -> @Sendable (_ source: Picture, _ output: Picture) -> [Claim] {
    { source, output in
        let (width, values) = (output.texels.width, output.texels.values)
        let right = values.indices.count { index in simd_reduce_max(simd_abs(values[index].rgb - expected(source, index % width, index / width))) <= tolerance }
        return [Claim("share of texels holding the color the formula gives", Float(right) / Float(values.count), in: share)]
    }
}

internal func maps(
    within tolerance: Float = 0.004, over share: ClosedRange<Float> = 0.999...1, _ formula: @escaping @Sendable (SIMD3<Float>) -> SIMD3<Float>
) -> @Sendable (_ source: Picture, _ output: Picture) -> [Claim] { equals(within: tolerance, over: share) { source, x, y in formula(source[x, y].rgb) } }

internal func grades(within tolerance: Float = 0.004, _ formula: @escaping @Sendable (SIMD3<Float>) -> SIMD3<Float>) -> @Sendable (_ source: Picture, _ output: Picture) -> [Claim] {
    let displayP3FromSRGB = simd_float3x3.sRGBFromDisplayP3.inverse
    return maps(within: tolerance) { color in displayP3FromSRGB * formula(simd_float3x3.sRGBFromDisplayP3 * color) }
}

internal func changes(
    light: ClosedRange<Float> = 0.9...1.1, detail: ClosedRange<Float> = 0.5...2, touched: ClosedRange<Float> = 0.5...1, balance: ClosedRange<Float>? = 0.5...1.6
) -> @Sendable (_ source: Picture, _ output: Picture) -> [Claim] {
    { source, output in
        let sides = balance.map { range in Claim("red from left to right against the source", output.balance / source.balance, in: range) }
        return [
            Claim("light against the source", output.light / source.light, in: light), Claim("detail against the source", output.detail / source.detail, in: detail),
            Claim("share of texels changed", output.share(differingFrom: source), in: touched)
        ] + [sides].compactMap(\.self)
    }
}
