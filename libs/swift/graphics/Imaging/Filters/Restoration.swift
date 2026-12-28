internal import Algorithms
public import Color
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_noise {
    public static let standard = Self(luminance: 1, chroma: 1)

    public init(luminance: Float, chroma: Float, levels: UInt32 = 5, profile: imaging_noise_profile? = nil, smoothShare: Float = 0.1, clipping: Float = 0.95) {
        self.init(
            reduction: .init(noise: profile ?? .init(), measured: profile == nil ? 1 : 0, luminance: luminance, chroma: chroma), measurement: .init(share: smoothShare, clipping: clipping),
            levels: levels)
    }

    public func plan(of picture: any MTLTexture, profile: (any MTLTexture)? = nil, strength: (any MTLTexture)? = nil, into quiet: any MTLTexture) -> Pass.Plan {
        let reading: [imaging_noise_role: Pass.Plan.Resource?] = [.picture: .texture(picture), .profile: profile.map { .texture($0) }, .strength: strength.map { .texture($0) }]
        return Pass.Plan(unsafe imaging_noise_plan, self, reading: reading, writing: [.quiet: .texture(quiet)], library: .imaging)
    }
}

extension imaging_extremum {
    public func plan(of picture: any MTLTexture, table: (any MTLTexture)? = nil, into extreme: any MTLTexture) -> Pass.Plan {
        var sized = self
        (sized.columns, sized.rows) = (UInt32(clamping: table?.width ?? 0), UInt32(clamping: table?.height ?? 0))
        let reading: [imaging_extremum_role: Pass.Plan.Resource?] = [.picture: .texture(picture), .table: table.map { .texture($0) }]
        return Pass.Plan(unsafe imaging_extremum_plan, sized, reading: reading, writing: [.extreme: .texture(extreme)], library: .imaging)
    }
}

extension imaging_deconvolution {
    public static let standard = Self(noise: 0.003)

    public init(
        noise: Float, smoothness: Float = 10, overshoot: Float = 0.5, clipping: Float = .infinity, rounds: UInt32 = 4, border: shading_texture_wrap = .clamp, shake: SIMD2<Float> = .zero, turn: Float = 0,
        corners: Float = 0, areas: SIMD2<UInt32> = .zero
    ) {
        self.init(
            filter: .init(width: 0, height: 0, noise: noise, smoothness: smoothness), overshoot: overshoot, clipping: clipping, rounds: rounds, across: border, down: border, shake: .init(x: shake.x, y: shake.y),
            turn: turn, corners: corners, columns: areas.x, rows: areas.y, origin: .init(), whole: .init())
    }

    public func plan(
        of picture: any MTLTexture, blurredBy spread: (any MTLTexture)? = nil, version: UInt64? = nil, strength: (any MTLTexture)? = nil, into restored: any MTLTexture
    ) -> Pass.Plan {
        var sized = self
        (sized.filter.width, sized.filter.height) = (UInt32(clamping: spread?.width ?? 0) / max(columns, 1), UInt32(clamping: spread?.height ?? 0) / max(rows, 1))
        let reading: [imaging_deconvolution_role: Pass.Plan.Resource?] = [
            .picture: .texture(picture), .spread: spread.map { .texture($0, version: version) }, .strength: strength.map { .texture($0) }
        ]
        return Pass.Plan(unsafe imaging_deconvolution_plan, sized, reading: reading, writing: [.restored: .texture(restored)], library: .imaging)
    }
}

extension imaging_guided_filter {
    public init(radius: Int, tolerance: Float, reduction: Int = 0, color: Float = 1, black: Float = 0, averagesRedAlone isScalar: Bool = false, luminance: SIMD3<Float> = Gamut.sRGB.luminanceWeights) {
        self.init(
            guide: .init(light: .init(luminance), color: color, black: black), tolerance: tolerance, radius: UInt32(clamping: radius), reduction: UInt32(clamping: reduction), scalar: isScalar ? 1 : 0)
    }

    public func plan(of picture: any MTLTexture, guide: (any MTLTexture)? = nil, weights: (any MTLTexture)? = nil, into smoothed: any MTLTexture) -> Pass.Plan {
        let reading: [imaging_guided_role: Pass.Plan.Resource?] = [.picture: .texture(picture), .guide: guide.map { .texture($0) }, .weights: weights.map { .texture($0) }]
        return Pass.Plan(unsafe imaging_guided_filter_plan, self, reading: reading, writing: [.smoothed: .texture(smoothed)], library: .imaging)
    }
}

extension imaging_fringe_removal {
    public func plan(of picture: any MTLTexture, into restored: any MTLTexture) -> Pass.Plan {
        Pass.Plan(
            unsafe imaging_fringe_removal_plan, self, reading: [imaging_restoration_role.picture: .texture(picture)], writing: [.restored: .texture(restored)], library: .imaging)
    }
}

extension imaging_flicker_removal {
    public init(amount: Float, limit: Float = 1) { self.init(amount: amount, limit: limit, origin: .init(), whole: .init()) }

    public func plan(of picture: any MTLTexture, levels: any MTLTexture, steady: any MTLTexture, into restored: any MTLTexture) -> Pass.Plan {
        let reading: [imaging_flicker_role: Pass.Plan.Resource?] = [.picture: .texture(picture), .levels: .texture(levels), .steady: .texture(steady)]
        return Pass.Plan(unsafe imaging_flicker_plan, self, reading: reading, writing: [.restored: .texture(restored)], library: .imaging)
    }
}

extension imaging_antialias {
    public func plan(of picture: any MTLTexture, keeping kept: (any MTLTexture)? = nil, into smooth: any MTLTexture) -> Pass.Plan {
        let reading: [imaging_antialiasing_role: Pass.Plan.Resource?] = [.picture: .texture(picture), .kept: kept.map { .texture($0) }]
        return Pass.Plan(unsafe imaging_antialiasing_plan, self, reading: reading, writing: [.smooth: .texture(smooth)], library: .imaging)
    }
}

extension imaging_debanding {
    public func plan(of picture: any MTLTexture, into restored: any MTLTexture) -> Pass.Plan {
        Pass.Plan(unsafe imaging_debanding_plan, self, reading: [imaging_restoration_role.picture: .texture(picture)], writing: [.restored: .texture(restored)], library: .imaging)
    }
}
