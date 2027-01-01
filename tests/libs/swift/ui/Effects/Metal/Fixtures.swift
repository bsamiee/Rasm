internal import CoreGraphics
internal import Fixtures
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import TestSupport
internal import Testing
internal import simd

@testable internal import Effects

// --- [FIXTURES] ------------------------------------------------------------------------

extension GPU {
    func coordinates(_ width: Int, _ height: Int, offset: Float16 = 0, blue: Float16 = 0.5) throws -> any MTLTexture {
        try device.texture(.rgba16, width, height) { x, y in SIMD4((Float16(x) + offset) / Float16(width), (Float16(y) + offset) / Float16(height), blue, 1) }
    }
}

extension FrameRing {
    func drawn<Value>(_ texels: Texels<Value>, _ width: Int, _ height: Int, _ draw: (any MTLTexture, inout PassGraph) throws(RenderingError) -> Void) async throws -> Raster<Value> {
        let output = try device.output(texels, width, height)
        _ = try await submit { graph throws(RenderingError) in try draw(output, &graph) }.completion()
        return try output.raster(texels)
    }
}

extension ComputeEffect {
    func drawn<Value>(over source: any MTLTexture, as texels: Texels<Value>, context: EffectContext = .idle, budget: EffectBudget = .full) async throws -> Raster<Value> {
        try await Renderer.shared(for: source.device).offscreen.drawn(texels, source.width, source.height) { output, graph throws(RenderingError) in
            let textures = EffectTextures(source: source, destination: output, session: ComputeEffectSession(device: source.device))
            try encode(textures, in: EffectFrame(covering: output, context: context, budget: budget), into: &graph)
        }
    }

    func sampledPositions(width: Int, height: Int, time: Double = 0) async throws -> Raster<SIMD2<Float>> {
        let source = try GPU.current.coordinates(width, height, offset: 0.5, blue: 1)
        let extent = SIMD2(Float(width), Float(height))
        let positions = try await drawn(over: source, as: .rgba16, context: EffectContext(time: time, destination: .extendedLinearSRGB)).map { texel in
            texel.z > 0 ? SIMD2<Float>(texel.lowHalf) / Float(texel.z) * extent : .zero
        }
        try #require(positions.values.allSatisfy { position in position.x.isFinite && position.y.isFinite })
        return positions
    }
}

extension RenderedTransition {
    func drawn<Value>(
        from source: any MTLTexture, to destination: (any MTLTexture)? = nil, at progress: Double, as texels: Texels<Value>,
        pixels: (source: shading_color_pixel?, destination: shading_color_pixel?, output: shading_color_pixel?) = (nil, nil, nil), budget: EffectBudget = .full
    ) async throws -> Raster<Value> {
        try await Renderer.shared(for: source.device).offscreen.drawn(texels, source.width, source.height) { output, graph throws(RenderingError) in
            try encode(from: source, progress: progress, into: output, graph: &graph, to: destination, pixels: pixels, in: EffectFrame(covering: output, budget: budget))
        }
    }
}

extension Raster<SIMD2<Float>> {
    func farthest(where isRead: @escaping (SIMD2<Float>) -> Bool = { _ in true }) throws -> Float {
        let distances = values.indices.lazy.compactMap { index -> Float? in
            let (y, x) = index.quotientAndRemainder(dividingBy: width)
            let here = SIMD2(Float(x) + 0.5, Float(y) + 0.5)
            return isRead(here) ? simd_distance(values[index], here) : nil
        }
        return try #require(distances.max())
    }
}
