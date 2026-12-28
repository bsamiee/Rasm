internal import Algorithms
public import Color
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_noise {
    public static let standard = Self(luminance: 1, chroma: 1)

    public init(luminance: Float, chroma: Float, levels: UInt32 = 5, profile: Noise_profile? = nil, smoothShare: Float = 0.1, clipping: Float = 0.95) {
        self.init(
            reduction: .init(noise: profile ?? .init(), measured: profile == nil ? 1 : 0, luminance: luminance, chroma: chroma), measurement: .init(share: smoothShare, clipping: clipping),
            levels: levels)
    }

    public func plan(of picture: any MTLTexture, profile: (any MTLTexture)? = nil, into quiet: any MTLTexture) -> Pass.Plan {
        let reading: [imaging_noise_role: Pass.Plan.Resource?] = [.picture: .texture(picture), .profile: profile.map { .texture($0) }]
        return Pass.Plan(imaging_noise_plan, self, reading: reading, writing: [.quiet: .texture(quiet)], library: .imaging)
    }
}

extension imaging_extremum {
    public func plan(of picture: any MTLTexture, into extreme: any MTLTexture) -> Pass.Plan {
        Pass.Plan(imaging_extremum_plan, self, reading: [imaging_extremum_role.picture: .texture(picture)], writing: [.extreme: .texture(extreme)], library: .imaging)
    }
}

extension imaging_deconvolution {
    public static let standard = Self(noise: 0.003)

    public init(noise: Float, smoothness: Float = 10, overshoot: Float = 0.5, clipping: Float = .infinity, rounds: UInt32 = 4, border: metal_wrap_mode_code = .clamp) {
        self.init(
            filter: .init(width: 0, height: 0, noise: noise, smoothness: smoothness), overshoot: overshoot, clipping: clipping, rounds: rounds, across: border, down: border)
    }

    public func plan(of picture: any MTLTexture, blurredBy spread: any MTLTexture, version: UInt64? = nil, into restored: any MTLTexture) -> Pass.Plan {
        let sized = Self(
            filter: .init(width: UInt32(clamping: spread.width), height: UInt32(clamping: spread.height), noise: filter.noise, smoothness: filter.smoothness), overshoot: overshoot, clipping: clipping,
            rounds: rounds, across: across, down: down)
        let reading: [imaging_deconvolution_role: Pass.Plan.Resource?] = [.picture: .texture(picture), .spread: .texture(spread, version: version)]
        return Pass.Plan(imaging_deconvolution_plan, sized, reading: reading, writing: [.restored: .texture(restored)], library: .imaging)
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

extension Antialias {
    public func plan(of picture: any MTLTexture, keeping kept: (any MTLTexture)? = nil, into smooth: any MTLTexture) -> Pass.Plan {
        let reading: [imaging_antialiasing_role: Pass.Plan.Resource?] = [.picture: .texture(picture), .kept: kept.map { .texture($0) }]
        return Pass.Plan(imaging_antialiasing_plan, self, reading: reading, writing: [.smooth: .texture(smooth)], library: .imaging)
    }
}

extension imaging_debanding: SingleImageKernel {
    public static let function = "imaging_deband"

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        try RenderingError.require([deband.radius, deband.threshold, deband.dither, deband.step].allSatisfy { $0.isFinite && $0 >= 0 }, .parameters)
    }
}
