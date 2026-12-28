internal import Color
internal import Darwin
public import ImagingLayout
public import ShadingLayout
internal import simd

// --- [GRADING] -------------------------------------------------------------------------

extension Affine_parameters { public static let neutral = Self(matrix: .identity) }

extension Range_parameters { public static let neutral = Self(gain: 1, offset: 0, low: -.infinity, high: .infinity) }

extension Cdl_parameters {
    public static let neutral = Self(forward: 1, clamps: 0, slope: .init(.one), offset: .init(.zero), power: .init(.one), saturation: 1, luma: .init(Gamut.sRGB.luminanceWeights))
}

extension Exponent_parameters { public static let neutral = Self(mon_curve: 0, mirror: 1, passthrough: 0, forward: 1, power: .init(.one), offset: .init(.zero)) }

extension Primary_parameters {
    public static let neutral = Self(
        offset: .init(.zero), anchor: 0, scale: .init(.one), black: 0, white: 1, power: .init(.one), luminance: .init(Gamut.sRGB.luminanceWeights), saturation: 1, vibrance: 0, clamp_black: -.infinity,
        clamp_white: .infinity, lift: .init(.zero), preserve_hue: 0)
}

extension Wheels_parameters {
    public static let neutral = Self(
        global: .init(.one), shadows: .init(.one), midtones: .init(.one), highlights: .init(.one), shadows_end: 0.3, highlights_start: 0.55, highlights_end: 1,
        luminance: .init(Gamut.sRGB.luminanceWeights), saturation: .init(.one))
}

extension Grading_style_parameters {
    public static let log = Self(saturation_scale: 4, style: .grading_style_code_log, encoding: .init())
    public static let video = Self(saturation_scale: 1.25, style: .grading_style_code_video, encoding: .init())
    public static let linear: Self = {
        let shift: Float = -0.000157849851665374
        return Self(
            saturation_scale: 1.4, style: .grading_style_code_linear,
            encoding: Log_curve_parameters(log2Slope: 1, logSideOffset: -log2(0.18 + shift), linearSideOffset: shift, below: 0.0041318374739483946))
    }()
}

extension Hue_weight_parameters {
    public static let neutral = Self(center: .init(.zero), width: .init(SIMD3(repeating: .infinity)), softness: .init(.zero), style: .video, luminance: .init(Gamut.sRGB.luminanceWeights))
}

extension Hue_range_parameters { public static let neutral = Self(within: .neutral, shift: 0, saturation: 1, gain: 1, tint: .zero, isolated: 0) }

extension Tone_parameters { public static let neutral = Self(zones: .init(), style: .video, zone_count: 0) }

extension Rgb_curve_parameters { public static let standard = Self(curves: .init(), style: .video, preserve_hue: 1) }

extension Hue_curve_parameters { public static let standard = Self(curves: .init(), style: .video, luminance: .init(Gamut.sRGB.luminanceWeights)) }

extension Ramp_parameters { public static let standard = Self(luminance: .init(Gamut.sRGB.luminanceWeights), offset: 0, darkest: 0, lightest: 1, colors: .init(), opacity: .init()) }

extension Channels_parameters {
    public static let neutral = Self(
        source: .init(), red: .channel_source_code_input_red, green: .channel_source_code_input_green, blue: .channel_source_code_input_blue, alpha: .channel_source_code_input_alpha)
}

extension Channel_curve_parameters {
    public init(_ table: ImageColorTable, domain: ClosedRange<Float> = 0...1) {
        self.init(
            table: .init(), domain_minimum: .init(SIMD3(repeating: domain.lowerBound)), domain_maximum: .init(SIMD3(repeating: domain.upperBound)), red: .init(), green: .init(), blue: .init(),
            length: UInt32(table.count), flags: [], hue_adjust: 0)
    }
}

extension Gamut_compression_parameters {
    public static let standard = Self(threshold: SIMD3(0.815, 0.803, 0.88), limit: SIMD3(1.147, 1.264, 1.312), power: 1.2)

    public init(threshold: SIMD3<Float>, limit: SIMD3<Float>, power: Float, inverted: Bool = false) {
        let start = SIMD3<Double>(threshold)
        let span = SIMD3<Double>(limit) - start
        let exponent = Double(power)
        let raised: SIMD3<Double> = pow((SIMD3<Double>.one - start) / span, SIMD3<Double>(repeating: -exponent))
        let divisor: SIMD3<Double> = pow(raised - 1, SIMD3<Double>(repeating: 1 / exponent))
        self.init(threshold: .init(threshold), scale: .init(SIMD3<Float>(span / divisor)), power: power, inverted: inverted ? 1 : 0)
    }
}

// --- [TRANSFERS] -----------------------------------------------------------------------

extension Log_curve_parameters {
    public static let acescct = Self(log2Slope: 1 / 17.52, logSideOffset: 9.72 / 17.52, below: 0.0078125)

    public init(log2Slope: Float, logSideOffset: Float, linearSideSlope: Float = 1, linearSideOffset: Float = 0, below knee: Float? = nil) {
        let slope = knee.map { (knee: Float) -> Float in
            let light: Float = linearSideSlope * knee + linearSideOffset
            return log2Slope * linearSideSlope / (light * Float(M_LN2))
        }
        self.init(
            log2_slope: .init(SIMD3(repeating: log2Slope)), log_side_offset: .init(SIMD3(repeating: logSideOffset)), linear_side_slope: .init(SIMD3(repeating: linearSideSlope)),
            linear_side_offset: .init(SIMD3(repeating: linearSideOffset)), has_camera: knee == nil ? 0 : 1, linear_side_break: .init(SIMD3(repeating: knee ?? 0)),
            linear_slope: .init(SIMD3(repeating: slope ?? 0)))
    }
}

extension Dynamic_range_parameters { public static let standard = Self(white: 203, peak: 1000) }

extension Log_parameters { public static let standard = Self(curve: .acescct, inverted: 0) }

extension Transfer_gamma_parameters { public static let standard = Self(transfer: .init(inverted: 0), exponent: 2.4, offset: 0.055) }

extension Transfer_pq_parameters { public static let standard = Self(transfer: .init(inverted: 0), range: .standard) }

extension Transfer_hlg_parameters { public static let standard = Self(transfer: .init(inverted: 0), range: .standard, luminance: .init(Gamut.rec2020.luminanceWeights), black: 0) }

extension Transfer_log_parameters {
    public static let standard = Self(
        transfer: .init(inverted: 0), curve: .acescct, has_lower_segment: 0, lower: .lower_segment_code_logarithmic, joint: 0, below: .acescct, scale: 1, shift: 0, exponent: 1)
}

// --- [TONE_CURVES] ---------------------------------------------------------------------

extension Tone_curve_parameters {
    public static let standard = Self(preserveHue: 1)

    public init(preserveHue: Float, isInverted: Bool = false) { self.init(preserve_hue: preserveHue, inverted: isInverted ? 1 : 0) }
}

extension Tone_curve_sigmoid_parameters {
    public static let standard = Self(contrast: 1.5)

    public init(contrast: Float, peak: Float, middleGray: Float = 0.18, shownGray: Float = 0.18, preserveHue: Float = 1) {
        self.init(
            tone_curve: .init(preserveHue: preserveHue), white: peak, offset: 0, exponent: contrast * peak / (peak - shownGray), skew: 1, middle_gray: middleGray, shown_gray: shownGray)
    }

    public init(contrast: Float, skew: Float = 0, black: Float = 0.000152, white: Float = 1, middleGray: Float = 0.18, preserveHue: Float = 1) {
        let (gray, target, floor) = (Double(middleGray), Double(white), Double(black))
        let paper = pow(5, -Double(skew))
        let response = pow(gray / target, 1 / paper)
        let slope = Double(contrast) * (1 - gray) / (1 - response)
        let film = slope / paper
        let fog: Double = pow(floor / target, 1 / paper)
        let compression: Double = log1p(-fog) - log1p(-response)
        let shift: Double = log(gray / floor) / slope + compression / film
        self.init(tone_curve: .init(preserveHue: preserveHue), white: white, offset: black > 0 ? Float(gray / expm1(shift)) : 0, exponent: Float(film), skew: Float(paper), middle_gray: middleGray,
            shown_gray: middleGray)
    }
}

extension Tone_curve_segmented_parameters {
    public static let standard = Self(toeStrength: 0.5, toeLength: 0.5, shoulderStops: 2, shoulderLength: 0.5, shoulderAngle: 1)

    public init(toeStrength: Float, toeLength: Float, shoulderStops: Float, shoulderLength: Float, shoulderAngle: Float, gamma: Float = 1, preserveHue: Float = 1) {
        let length: Float = min(max(toeLength, 0), 1)
        let strength: Float = min(max(toeStrength, 0), 1)
        let bend: Float = min(max(shoulderLength, 1e-5), 0.99999)
        let stops: Float = max(shoulderStops, 0)
        let toe: Float = 0.5 * pow(length, 2.2)
        let lift: Float = (1 - strength) * toe
        let shoulder: Float = toe + (1 - bend) * (1 - lift)
        let white: Float = toe - lift + exp2(stops)
        let overshoot: Float = min(max(shoulderAngle, 0), 1) * stops
        self.init(tone_curve: .init(preserveHue: preserveHue), toe: SIMD2(toe, lift), shoulder: shoulder, end: white * (1 + 2 * overshoot), top: 1 + 0.5 * overshoot, gamma: gamma, white: white)
    }
}

extension Tone_curve_logarithmic_parameters { public static let standard = Self(statistic: .init(), tone_curve: .standard, white: 11.2, bias: 0.85, scale: 1) }

extension Tone_curve_rational_parameters {
    public static let reinhard = tone_curve_reinhard(.standard, .infinity)
    public static let reinhardExtended = tone_curve_reinhard(.standard, 11.2)
    public static let hable = tone_curve_hable(.standard, 0.15, 0.5, 0.1, 0.2, 0.02, 0.3, 11.2)
    public static let acesFitted = tone_curve_aces_fitted(.standard)
}

extension Eetf_parameters { public static let standard = Self(source: 4000, peak: 1000, black: 0, knee_offset: 0.5, signal: .standard) }

extension Photoreceptor_parameters {
    public static let standard = Self(
        intensity: 0, has_contrast: 0, contrast: 0, light: 0, chromatic: 0, luminance: .init(Gamut.sRGB.luminanceWeights), log_mean: .init(), log_maximum: .init(), log_minimum: .init(),
        mean_color: .init())
}

// --- [QUANTIZATION] --------------------------------------------------------------------

extension Quantized {
    public static let standard = Self(max_code: 255, amount: 1, evenness: 1, kept_hue: 0, curve: .linear, mixture: 0, dither: .init(.threshold_code_sequence))
    public static let posterized = Self(max_code: 5, amount: 0, evenness: 0, kept_hue: 0, curve: .linear, mixture: 0, dither: .init(.threshold_code_dispersed))
}

// --- [FILM] ----------------------------------------------------------------------------

extension Photon_noise_parameters {
    public static let standard = Self(
        hot: .init(), size: 1 / 1080, row: 0, shot: 0.046875 * 0.046875, read: 0.0015 * 0.0015, mix: .channels(0.65), luminance: .init(Gamut.sRGB.luminanceWeights),
        seed: .init(seed: 0, draw: 0, stream: Self.self), defect_weights: .zero, defect_crosstalk: 0, defect_softness: 0, window: .init())
}

extension Picture_grain {
    public init(_ stock: film_stock_code, pixelMicrometers: Float, amount: SIMD3<Float> = .one, chroma: Float = 1, origin: metal_grid_origin = .init(), seed: UInt32 = 0, frame: UInt32 = 0) {
        self.init(
            scan: .init(),
            grain: .init(format: .init(pixel: pixelMicrometers, stage: .camera), origin: origin, seed: .init(seed: Int32(bitPattern: seed), draw: frame, stream: Self.self), amount: .init(amount)),
            stock: stock, chroma: chroma)
    }
}

extension Picture_damage {
    public init(
        _ stock: film_stock_code, pixelMicrometers: Float, frameMicrometers: SIMD2<Float>, pitchMicrometers: Float, index: UInt32, origin: metal_grid_origin = .init(), defocus: Float = 0,
        lamp: SIMD2<Float> = .zero, fading: SIMD3<Float> = .zero, unevenness: (amount: Float, size: Float) = (0, 1), seed: UInt32 = 0
    ) {
        self.init(
            damage: .init(
                format: .init(pixel: pixelMicrometers, stage: .print), origin: origin, frame: frameMicrometers, pitch: pitchMicrometers, index: index, defocus: defocus, lamp: lamp,
                fading: .init(fading), unevenness: unevenness.amount, unevenness_size: unevenness.size, seed: .init(seed: Int32(bitPattern: seed), draw: 0, stream: Self.self), populations: 0),
            stock: stock)
    }
}

extension Flicker_stops {
    public static let standard = Self(
        depth: 0.03, position: 0, octaves: .init(detail: 1, roughness: 0.5, lacunarity: 2, damping: 0, advection: 0, turn: 0), seed: .init(seed: 0, draw: 0, stream: Self.self))
}

// --- [LIGHT] ---------------------------------------------------------------------------

extension Bright_pass_parameters { public static let standard = Self(threshold: 0.65, knee: 0.15) }

extension Edge_source_luma_parameters { public static let standard = Self(luminance: .init(Gamut.sRGB.luminanceWeights)) }

extension Lens_focus {
    public init(focalLength: Float = 0, fNumber: Float = 0, sensorHeight: Float = 0, at distance: Double) {
        let nearest = Float(distance)
        self.init(focal_length: focalLength, f_number: fNumber, sensor_height: sensorHeight, distance: nearest, residual: Float(distance - Double(nearest)))
    }
}

extension Defocus_radius {
    public init(focus: Lens_focus, scale: Float = 1, least: Float = 0, limit: Float, projection: metal_projection_parameters = .init(), normal: SIMD3<Float> = .zero) {
        self.init(scale: .init(coverage: .init(), value: scale, least: least), focus: focus, limit: limit, projection: projection, normal: packed_float3(normal))
    }
}

extension World_position_parameters { public init(camera: metal_camera_parameters) { self.init(camera: camera, axes: .identity) } }

// --- [OVERLAYS] ------------------------------------------------------------------------

extension Difference_parameters {
    public static let standard = Self(reference: .init(), reach: .init(), gain: 1, low: 0, high: 0, floor: 0, midpoint: 0.5, alpha_base: 1, alpha_limit: 1, alpha_slope: 0, scaled: 0, pad: 0)
}

extension Overlay {
    public static let contours = Self(
        field: .init(), above: .init(), below: .init(), hatch: .init(), luminance: .init(Gamut.sRGB.luminanceWeights), reference: 0.18, origin: 0, spacing: 1, origin_width: 3, line_width: 1.5,
        above_opacity: 1, below_opacity: 1, kept_from: .infinity, saturation: 1, dim: 1, hatched_from: .infinity, hatch_opacity: 0, hatch_phase: 0, hatch_duty: 0.5, hatch_filter: 0,
        hatch_wave: Self.hatch(pitch: 8))
    public static let isolation = Self(
        field: .init(), above: .init(), below: .init(), hatch: .init(), luminance: .init(Gamut.sRGB.luminanceWeights), reference: 0, origin: 0.5, spacing: 0, origin_width: 1.5, line_width: 0,
        above_opacity: 0, below_opacity: 1, kept_from: 0.5, saturation: 0, dim: 0.5, hatched_from: 0.5, hatch_opacity: 0, hatch_phase: 0, hatch_duty: 0.5, hatch_filter: 0,
        hatch_wave: Self.hatch(pitch: 8))

    public static func hatch(pitch: Float, turn: Float = 0) -> SIMD2<Float> { SIMD2(cos(turn) - sin(turn), cos(turn) + sin(turn)) / pitch }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension metal_seed_parameters {
    package init(seed: Int32, draw: UInt32, stream: Any.Type) {
        self.init(seed: seed, draw: draw, stream: String(reflecting: stream).utf8.reduce(2_166_136_261) { key, byte in (key ^ UInt32(byte)) &* 16_777_619 })
    }
}

extension packed_float3 { package init(_ value: SIMD3<Float>) { self.init(x: value.x, y: value.y, z: value.z) } }
extension Light_weights { public init(_ weights: SIMD3<Float>) { self.init(rgb: .init(weights)) } }


extension metal_packed_float4x4 { fileprivate static let identity = Self(rows: (SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(0, 0, 0, 1))) }

extension SIMD4<Float> { fileprivate static func channels(_ share: Float) -> Self { Self(share.squareRoot(), share.squareRoot(), share.squareRoot(), (1 - share).squareRoot()) } }
