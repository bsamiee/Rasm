internal import CustomDump
internal import Fixtures
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ImageConvolutionTests {
    @Test func blursAWideEdgeToTheIntegralOfItsGaussian() async throws {
        let device = try GPU.current.device
        let side = 256
        let sigma = 12.0
        let image = try device.texture(.rgba32, side, side) { x, _ in SIMD4(repeating: x < side / 2 ? 0 : 1) }
        _ = try await Renderer.shared(for: device).run(ImageConvolution.smooth(sigma, in: image, maximumReach: side))
        let expected = Raster(width: side, height: side) { x, _ in SIMD4<Float>(repeating: Float(0.5 * (1 + erf((Double(x - side / 2) + 0.5) / (sigma * 2.0.squareRoot()))))) }
        expectNoDifference(try image.raster(.rgba32).snapped(to: expected, within: 0.01), expected)
    }

    @Test(arguments: [(false, Float(0.65)), (true, Float(0.25))]) func addsTheDetailOfAPictureToASmallerEstimate(isDenoised: Bool, speck: Float) async throws {
        let device = try GPU.current.device
        let gray = { (value: Float) in SIMD4<Float>(value, value, value, 1) }
        let source = try device.texture(.rgba32, 8, 8) { x, y in gray(x == 4 && y == 4 ? 0.9 : 0.5) }
        let reference = try device.texture(.rgba32, 2, 2) { _, _ in gray(0.5) }
        let estimate = try device.texture(.rgba32, 2, 2) { _, _ in gray(0.25) }
        let output = try device.output(.rgba32, 8, 8)
        _ = try await Renderer.shared(for: device).run(ImageConvolution.restoringDetail(of: source, from: reference, to: estimate, into: output, isDenoised: isDenoised))
        let pixels = try output.raster(.rgba32)
        expectNoDifference([pixels[4, 4], pixels[0, 0]].map { pixel in pixel.x }.map { value in (value * 1_000).rounded() / 1_000 }, [speck, 0.25])
    }

    @Test(arguments: [false, true]) func everyFeatureIsTheSumOverItsWindowAcrossPartialTiles(spatial: Bool) async throws {
        let device = try GPU.current.device
        let renderer = try Renderer.shared(for: device)
        let inputs = 19
        let outputs = 35
        let (width, height, batches, window) = spatial ? (13, 9, 2, 3) : (37, 1, 1, 1)
        let (sourceWidth, sourceHeight) = (width + window - 1, height + window - 1)
        let field = spatial ? [sourceWidth, sourceHeight, batches] : [width]
        let sites = spatial ? [width, height, batches] : [width]
        let count = sites.reduce(outputs, *)
        let terms = inputs * window * window
        let slope: Float = 0.25
        let samples = (0..<field.reduce(inputs, *)).map { Float(($0 * 17 + $0 / inputs * 7) % 31 - 15) }
        let coefficients = (0..<(outputs * terms)).map { Float(($0 * 13 + $0 / outputs * 3) % 37 - 18) }
        let bias = (0..<outputs).map { Float($0 - outputs / 2) }
        func tensor(_ shape: [Int], _ values: [Float]) throws -> any MTLTensor {
            let descriptor = MTLTensorDescriptor()
            descriptor.dataType = .float32
            descriptor.usage = .compute
            descriptor.dimensions = try #require(MTLTensorExtents(shape))
            descriptor.strides = MTLTensorExtents(shape.indices.map { shape.prefix($0).reduce(1, *) })
            let storage = try device.buffer(copying: values.span)
            return try storage.makeTensor(descriptor: descriptor, offset: 0)
        }
        let source = try tensor([inputs] + field, samples)
        let kernel = try tensor([outputs, inputs] + (spatial ? [window, window] : []), coefficients)
        let target = try tensor([outputs] + sites, Array(repeating: .nan, count: count))
        let expected = (0..<count).map { index -> Float in
            let (site, channel) = index.quotientAndRemainder(dividingBy: outputs)
            let (row, x) = site.quotientAndRemainder(dividingBy: width)
            let (batch, y) = row.quotientAndRemainder(dividingBy: height)
            let origin = (batch * sourceHeight + y) * sourceWidth + x
            let value = (0..<terms).reduce(bias[channel]) { sum, tap in
                let (pixel, input) = tap.quotientAndRemainder(dividingBy: inputs)
                let (dy, dx) = pixel.quotientAndRemainder(dividingBy: window)
                let sample = (origin + dy * sourceWidth + dx) * inputs + input
                return sum + samples[sample] * coefficients[tap * outputs + channel]
            }
            return max(value, slope * value)
        }
        let passes = try ImageConvolution.features(from: source, weights: kernel, bias: tensor([outputs], bias), negativeSlope: slope, into: target)
        _ = try await renderer.run(passes)
        let storage = try #require(target.buffer)
        let actual = unsafe Array(UnsafeBufferPointer(start: storage.contents().assumingMemoryBound(to: Float.self), count: expected.count))
        expectNoDifference(actual, expected)
    }
}
