internal import Color
public import CoreGraphics
internal import Encoding
public import Imaging
internal import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct SurfaceLumaSensor: Sendable {
    public enum Sampling: Sendable {
        case bounded
        case exact
    }

    public let maxAnalysisDimension: Int
    private let renderer: Renderer

    public init(device: (any MTLDevice)? = nil, renderer: Renderer? = nil, maxAnalysisDimension: Int = 256) throws(RenderingError) {
        self.renderer = try renderer.orShared(for: device)
        self.maxAnalysisDimension = max(1, maxAnalysisDimension)
    }

    @concurrent public func polarity(
        of texture: any MTLTexture, pixels: shading_color_pixel = .init(space: .extendedLinearSRGB), sampling: Sampling = .bounded, hysteresis: LumaHysteresis = LumaHysteresis()
    ) async throws(RenderingError) -> ColorScheme? { try await measureLuminance(of: texture, pixels: pixels, sampling: sampling).map(hysteresis.resolved(for:)) }

    @concurrent public static func polarity(of image: CGImage, longestSide: Int? = 256, hysteresis: LumaHysteresis = LumaHysteresis()) async throws(RenderingError) -> ColorScheme? {
        try await measureLuminance(of: image, longestSide: longestSide).map(hysteresis.resolved(for:))
    }

    @concurrent public func measureLuminance(
        of texture: any MTLTexture, pixels: shading_color_pixel = .init(space: .extendedLinearSRGB), sampling: Sampling = .bounded
    ) async throws(RenderingError) -> Double? {
        try RenderingError.require(texture.device === renderer.device, .sameDevice)
        try RenderingError.require(texture.textureType == .type2D, .textureType(.type2D))
        try RenderingError.require(texture.allows(.shaderRead), .textureUsage(.shaderRead))
        let grid = try sampling == .bounded ? CGSize(width: texture.width, height: texture.height).fittedPixels(longestSide: maxAnalysisDimension) : (width: texture.width, height: texture.height)
        let size = SIMD2(grid.width, grid.height)
        let stored = pixels.stored(in: texture.pixelFormat)
        let direct = size == texture.extent && stored.encoding.transfer == .linear
        let linear = direct ? stored : shading_color_pixel(encoding: stored.encoding.linear, alpha: .premultiplied)
        let descriptor = MTLTextureDescriptor.plane(.rgba32Float, over: .one, usage: .shaderWrite)
        descriptor.storageMode = .shared
        let result = try renderer.device.texture(descriptor)
        let measure = Pass.recorded(String(describing: Self.self)) { graph throws(RenderingError) in
            let light = try direct ? texture : graph.texture(.plane(.rgba32Float, over: size, usage: [.shaderRead, .renderTarget]))
            let stages = try direct ? [] : ImagePresentation(blend: .disabled).passes(texture, into: light, color: .init(from: pixels, to: linear))
            let xyz = linear.encoding.gamut.to_xyz
            var levels = imaging_measured(.levels, light: SIMD3(xyz.c0.y, xyz.c1.y, xyz.c2.y), alpha: linear.alpha)
            levels.coverage = 1
            let plan = try PictureMeasurement(rows: [levels], isSingleColumn: true).plan(of: light, writing: [.readings: .texture(result)])
            try graph.encode(stages + [.plan(plan)])
        }
        _ = try await renderer.run([measure])
        let reading = try result.rgba32FloatTexels()[0]
        return reading.w > 0 ? Double(max(reading.x, 0)) : nil
    }

    @concurrent public static func measureLuminance(of image: CGImage, longestSide: Int? = 256) async throws(RenderingError) -> Double? {
        let limit = max(1, longestSide ?? max(image.width, image.height))
        let (width, height) = try CGSize(width: image.width, height: image.height).fittedPixels(longestSide: limit)
        let linear = PixelColorSpace.extendedLinearSRGB
        let space = try RenderingError.require(linear.cgColorSpace, or: .unavailable(.colorSpace(linear.name as String)))
        let canvas = try BitmapLayout.rgba32Float.context(width: width, height: height, in: space)
        canvas.setBlendMode(.copy)
        canvas.interpolationQuality = .high
        try RenderingError.require(canvas.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height), options: nil), .renderFailed(nil))
        let sum = try canvas.withBitmapBytes { bytes, stride in
            (0..<height).reduce(SIMD4<Double>.zero) { total, row in
                let start = row * stride
                return (0..<width).reduce(total) { sum, column in
                    let pixel = bytes.load(fromByteOffset: start + column * MemoryLayout<SIMD4<Float>>.stride, as: SIMD4<Float>.self)
                    return pixel.w > 0 && pixel.isFinite ? sum + SIMD4<Double>(pixel) : sum
                }
            }
        }
        let light = simd.dot(sum, SIMD4(linear.gamut.toXYZ.transpose[1], 0))
        return sum.w > 0 ? max(0, light) / sum.w : nil
    }
}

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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGContext {
    func withBitmapBytes<Value>(_ body: (RawSpan, Int) -> Value) throws(RenderingError) -> Value {
        let base = try unsafe RenderingError.require(data, or: .unavailable(.bitmapContext(width: width, height: height)))
        let stride = bytesPerRow
        return withExtendedLifetime(self) { unsafe body(RawSpan(_unsafeStart: base, byteCount: stride * height), stride) }
    }
}
