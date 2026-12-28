internal import Algorithms
public import Color
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public enum ImageExtremum: Equatable, Sendable {
    case row(radius: Float)
    case column(radius: Float)
    case square(radius: Float)
    case octagon(radius: Float)

    private var lines: [Extremum] {
        func line(_ radius: Float, _ across: Int32, _ down: Int32) -> Extremum { Extremum(radius: radius, across: across, down: down) }
        func eightSided(_ radius: Float, slant: Float) -> [Extremum] { [line(radius - 2 * slant, 1, 0), line(radius - 2 * slant, 0, 1), line(slant, 1, 1), line(slant, -1, 1)] }
        return switch self {
        case .row(let radius): [line(radius, 1, 0)]
        case .column(let radius): [line(radius, 0, 1)]
        case .square(let radius): [line(radius, 1, 0), line(radius, 0, 1)]
        case .octagon(let radius): eightSided(radius, slant: (radius * (1 - Float(0.5).squareRoot())).rounded(.towardZero))
        }
    }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] { try Self.passes(lines, from: source, into: target) }

    private static func passes(_ lines: [Extremum], from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target)
        try RenderingError.require(lines.allSatisfy { $0.radius.isFinite && abs($0.radius) <= Float(max(target.width, target.height)) }, .parameters)
        let reaching = lines.filter { $0.radius != 0 }
        let drawn = reaching.isEmpty ? Array(lines.prefix(1)) : reaching
        let descriptor = MTLTextureDescriptor()
        (descriptor.textureType, descriptor.pixelFormat, descriptor.width, descriptor.height, descriptor.arrayLength) = (.type2DArray, .rgba32Float, source.width, source.height, 2)
        (descriptor.storageMode, descriptor.usage) = (.private, [.shaderRead, .shaderWrite])
        let runs = try target.device.texture(descriptor)
        let intermediate = drawn.dropLast()
        let held = try intermediate.prefix(2).map { _ throws(RenderingError) in try ImageGPU.surface(source) }
        let pictures = [source] + held.cycled().prefix(intermediate.count) + [target]
        return zip(pictures.adjacentPairs(), drawn).flatMap { planes, line in
            let sweeps = MTLSize(width: line.down == 0 ? 1 : source.width, height: line.down == 0 ? source.height : 1, depth: 2)
            return [
                ImageGPU.kernel("imaging_extremum_runs", into: runs, reading: [planes.0], buffers: [.value(line)], grid: .threads(sweeps)),
                ImageGPU.kernel("imaging_extremum", into: planes.1, reading: [planes.0, runs], buffers: [.value(line)])
            ]
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_noise {
    public func plan(of picture: any MTLTexture, profile: (any MTLTexture)? = nil, into quiet: any MTLTexture) -> Pass.Plan {
        let reading: [imaging_noise_role: Pass.Plan.Resource?] = [.picture: .texture(picture), .profile: profile.map { .texture($0) }]
        return Pass.Plan(imaging_noise_plan, self, reading: reading, writing: [.quiet: .texture(quiet)], library: .imaging)
    }
}

extension imaging_deconvolution {
    public func plan(of picture: any MTLTexture, blurredBy spread: any MTLTexture, into restored: any MTLTexture) -> Pass.Plan {
        let reading: [imaging_deconvolution_role: Pass.Plan.Resource?] = [.picture: .texture(picture), .spread: .texture(spread)]
        return Pass.Plan(imaging_deconvolution_plan, self, reading: reading, writing: [.restored: .texture(restored)], library: .imaging)
    }
}

extension imaging_guided_filter {
    public init(
        radius: Int, tolerance: Float, reduction: Int = 0, color: Float = 1, black: Float = 0, averagesRedAlone isScalar: Bool = false, luminance: SIMD3<Float> = Gamut.sRGB.luminanceWeights
    ) {
        self.init(
            guide: .init(light: .init(luminance), color: color, black: black), tolerance: tolerance, radius: UInt32(clamping: radius), reduction: UInt32(clamping: reduction), scalar: isScalar ? 1 : 0)
    }

    public func plan(of picture: any MTLTexture, guide: (any MTLTexture)? = nil, weights: (any MTLTexture)? = nil, into smoothed: any MTLTexture) -> Pass.Plan {
        let reading: [imaging_guided_role: Pass.Plan.Resource?] = [.picture: .texture(picture), .guide: guide.map { .texture($0) }, .weights: weights.map { .texture($0) }]
        return Pass.Plan(imaging_guided_filter_plan, self, reading: reading, writing: [.smoothed: .texture(smoothed)], library: .imaging)
    }
}

extension Fringe_removal: SingleImageKernel {
    public static let function = "imaging_fringes_removed"

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(radius.isFinite && radius > 0 && contrast.isFinite && contrast > 0 && (0...1).contains(amount) && hue.isFinite && width > 0 && width <= 0.5, .parameters)
    }
}

extension Flicker_removal: ImageKernel {
    public static let function = "imaging_flicker_removed"

    public func validate(into _: any MTLTexture) throws(RenderingError) { try RenderingError.require((0...1).contains(amount) && limit.isFinite && limit >= 0, .parameters) }

    public func passes(from source: any MTLTexture, levels: any MTLTexture, steady: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        [try ImageGPU.pass(self, into: target, matching: [source], sampling: [levels, steady])]
    }
}
