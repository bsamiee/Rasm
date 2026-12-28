internal import Accelerate
internal import Color
public import CoreGraphics
internal import EffectsLayout
internal import Imaging
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct LumaHysteresis: Equatable, Sendable {
    public let deadband: ClosedRange<Double>
    public private(set) var polarity: ColorScheme

    public init(initial: ColorScheme = .dark, deadband: ClosedRange<Double> = 0.4...0.6) {
        self.deadband = deadband.clamped(to: 0...1)
        polarity = initial
    }

    public mutating func update(luminance: Double) -> ColorScheme {
        polarity = resolved(for: luminance)
        return polarity
    }

    public func resolved(for luminance: Double) -> ColorScheme {
        switch luminance {
        case deadband.upperBound...: .light
        case ...deadband.lowerBound: .dark
        default: polarity
        }
    }
}

public struct SurfaceLumaSensor: Sendable {
    public enum Sampling: Sendable {
        case bounded
        case exact
    }

    public let maxAnalysisDimension: Int
    private let threadsPerThreadgroup: MTLSize?
    private let renderer: Renderer

    public init(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice(), maxAnalysisDimension: Int = 256, threadsPerThreadgroup: MTLSize? = nil) throws(RenderingError) {
        renderer =
            switch device {
            case let device?: try Renderer.shared(for: device)
            case nil: throw .metal4Unsupported
            }
        self.maxAnalysisDimension = max(1, maxAnalysisDimension)
        self.threadsPerThreadgroup = threadsPerThreadgroup
    }

    @concurrent public func polarity(
        of texture: any MTLTexture, pixels: metal_pixel_encoding = .init(space: .extendedLinearSRGB), sampling: Sampling = .bounded, hysteresis: LumaHysteresis = LumaHysteresis()
    ) async throws(RenderingError) -> ColorScheme? { try await measureLuminance(of: texture, pixels: pixels, sampling: sampling).map(hysteresis.resolved(for:)) }

    @concurrent public static func polarity(of image: CGImage, longestSide: Int? = 256, hysteresis: LumaHysteresis = LumaHysteresis()) async throws(RenderingError) -> ColorScheme? {
        try await measureLuminance(of: image, longestSide: longestSide).map(hysteresis.resolved(for:))
    }

    @concurrent public func measureLuminance(
        of texture: any MTLTexture, pixels: metal_pixel_encoding = .init(space: .extendedLinearSRGB), sampling: Sampling = .bounded
    ) async throws(RenderingError) -> Double? {
        switch texture.textureType {
        case _ where texture.device !== renderer.device: throw .unmet(.sameDevice)
        case .type2D where !texture.isFramebufferOnly && (texture.usage.isEmpty || texture.usage.contains(.shaderRead)): try await reduce(texture, pixels: pixels, sampling: sampling)
        case .type2D: throw .unmet(.textureUsage(texture.usage))
        case let type: throw .unmet(.textureType(type))
        }
    }

    @concurrent public static func measureLuminance(of image: CGImage, longestSide: Int? = 256) async throws(RenderingError) -> Double? {
        let limit = max(1, longestSide ?? max(image.width, image.height))
        let (width, height) = try CGSize(width: image.width, height: image.height).fittedPixels(longestSide: limit)
        let bitmap = CGBitmapInfo(alpha: .premultipliedLast, component: .float, byteOrder: .order32Little)
        let context = PixelColorSpace.extendedLinearSRGB.cgColorSpace.flatMap { color in
            unsafe CGContext(
                data: nil, width: width, height: height, bitsPerComponent: MemoryLayout<Float>.size * UInt8.bitWidth, bytesPerRow: width * MemoryLayout<SIMD4<Float>>.stride, space: color,
                bitmapInfo: bitmap)
        }
        switch (context, unsafe context?.data) {
        case (let canvas?, let bytes?):
            canvas.setBlendMode(.copy)
            canvas.interpolationQuality = .high
            canvas.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            let pixels = unsafe bytes.assumingMemoryBound(to: Float.self)
            let sums: [Double] = (0..<4).map { channel in
                (0..<height).reduce(0) { total, row in
                    var sum: Float = 0
                    unsafe vDSP_sve(pixels + 4 * row * width + channel, 4, &sum, vDSP_Length(width))
                    return total + Double(sum)
                }
            }
            let weights = SIMD3<Double>(Gamut.sRGB.luminanceWeights)
            let light: Double = sums[0] * weights.x + sums[1] * weights.y + sums[2] * weights.z
            return withExtendedLifetime(canvas) { sums[3] > 0 ? max(0, light) / sums[3] : nil }
        case (nil, _), (_, nil): throw .unreadableImage(nil)
        }
    }

    private func reduce(_ texture: any MTLTexture, pixels: metal_pixel_encoding, sampling: Sampling) async throws(RenderingError) -> Double? {
        let grid = try sampling == .bounded ? CGSize(width: texture.width, height: texture.height).fittedPixels(longestSide: maxAnalysisDimension) : (width: texture.width, height: texture.height)
        let record = shader_luma_sampling(grid: SIMD2(UInt32(grid.width), UInt32(grid.height)), pixels: pixels.stored(in: texture.pixelFormat))
        let result = try renderer.device.buffer(copying: shader_luma_reduce_result())
        let pass = EffectLibrary.pass(
            "surface_luma_reduce", textures: [texture], buffers: [.buffer(result), .value(record)],
            grid: .threads(MTLSize(width: grid.width, height: grid.height, depth: 1), threadsPerThreadgroup: threadsPerThreadgroup))
        _ = try await renderer.run([pass], bundle: EffectLibrary.bundle)
        let reduced = unsafe UnsafeRawPointer(result.contents()).load(as: shader_luma_reduce_result.self)
        return reduced.sum_weight > 0 ? Double(reduced.sum_luma) / Double(reduced.sum_weight) : nil
    }
}
