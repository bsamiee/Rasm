public import Color
internal import Darwin
public import ImagingLayout
internal import Rendering
public import ShadingLayout
public import simd

// --- [LIGHT] ---------------------------------------------------------------------------

extension packed_float3 {
    internal static let luminance = Self(Gamut.sRGB.luminanceWeights)

    public init(oklab color: PerceptualColor) { self.init(SIMD3<Float>(color.oklab)) }
}

extension Light_weights { public init(_ weights: SIMD3<Float>) { self.init(rgb: .init(weights)) } }

extension imaging_edge_source { public init(_ measure: imaging_measure) { self.init(measure: measure, light: .init(rgb: .luminance)) } }

extension metal_working_gamut {
    public init(_ gamut: Gamut) {
        func packed(_ matrix: simd_double3x3) -> metal_packed_float3x3 { .init(c0: .init(SIMD3<Float>(matrix[0])), c1: .init(SIMD3<Float>(matrix[1])), c2: .init(SIMD3<Float>(matrix[2]))) }
        self.init(to_xyz: packed(gamut.toXYZ), from_xyz: packed(gamut.fromXYZ))
    }
}

extension shading_color_encoding {
    public var gamut: metal_working_gamut {
        switch primaries {
        case .rec709: rec709_gamut
        case .display_p3: display_p3_gamut
        case .rec2020: rec2020_gamut
        case .acescg: acescg_gamut
        }
    }
}

// --- [GRADING] -------------------------------------------------------------------------

extension Affine_parameters {
    public init(_ matrix: simd_double3x3, offset: SIMD3<Float> = .zero) {
        func column(_ index: Int) -> SIMD4<Float> { SIMD4(SIMD3<Float>(matrix[index]), 0) }
        self.init(matrix: .init(rows: (column(0), column(1), column(2), SIMD4(offset, 1))))
    }

    public init(from source: Gamut, to target: Gamut) { self.init(source.conversion(to: target)) }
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

extension Cube_parameters {
    internal init(size: Int, minimum: SIMD3<Float>, maximum: SIMD3<Float>, interpolation: Lut_interpolation_code, keptTone: Float, keptColor: Float, isExtended: Bool) {
        self.init(
            interpolation: interpolation, size: UInt32(size), domain_minimum: .init(minimum), domain_maximum: .init(maximum), lattice: .init(), volume: .init(), kept_tone: min(max(keptTone, 0), 1),
            kept_color: min(max(keptColor, 0), 1), extended: isExtended ? 1 : 0, reserved: 0)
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

extension Quantized { public static let standard = Self(max_code: 255, amount: 1, evenness: 1, kept_hue: 0, curve: .linear, mixture: 0, dither: .init(.threshold_code_sequence)) }

extension Photoreceptor_parameters {
    public static let standard = Self(
        intensity: 0, has_contrast: 0, contrast: 0, light: 0, chromatic: 0, luminance: .luminance, log_mean: .init(), log_maximum: .init(), log_minimum: .init(), mean_color: .init())
}

extension Picture_grain {
    public init(_ stock: Film_stock, pixelMicrometers: Float, amount: SIMD3<Float> = .one, chroma: Float = 1, origin: metal_grid_origin = .init(), seed: UInt32 = 0, frame: UInt32 = 0) {
        self.init(
            scan: .init(), grain: .init(frame: .init(gauge: .init(), stage: .camera, index: frame, reel: seed, pixel: pixelMicrometers, origin: origin), amount: .init(amount)), crystals: stock.grain,
            ceiling: film_ceilings(stock), image: stock.image, chroma: chroma)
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

extension shading_transfer {
    public static let linear = Self()
    public static let sRGB = power(2.4, offset: 0.055)
    public static let acescct = logarithmic(.acescct)

    public static func power(_ exponent: Float, offset: Float = 0, below: shading_transfer_below = .mirrored) -> Self {
        var curve = Self()
        (curve.law, curve.below, curve.exponent, curve.offset) = (.power, below, .init(SIMD3(repeating: exponent)), .init(SIMD3(repeating: offset)))
        return curve
    }

    public static func logarithmic(_ logarithm: Log_curve_parameters, below: shading_transfer_below = .continued) -> Self {
        var curve = Self()
        (curve.law, curve.below, curve.logarithm) = (.logarithmic, below, logarithm)
        return curve
    }

    public static func pq(_ range: Dynamic_range_parameters = .standard) -> Self {
        var curve = Self()
        (curve.law, curve.range) = (.pq, range)
        return curve
    }

    public static func hlg(_ range: Dynamic_range_parameters = .standard, black: Float = 0) -> Self {
        var curve = Self()
        (curve.law, curve.range, curve.black, curve.luminance) = (.hlg, range, black, .init(Gamut.rec2020.luminanceWeights))
        return curve
    }
}

// --- [OVERLAYS] ------------------------------------------------------------------------

extension Difference_parameters {
    public static let standard = Self(reference: .init(), reach: .init(), gain: 1, low: 0, high: 0, floor: 0, midpoint: 0.5, alpha_base: 1, alpha_limit: 1, alpha_slope: 0, scaled: 0, pad: 0)
}

extension imaging_overlay {
    public static let contours = Self(
        field: .init(), above: .init(), below: .init(), hatch: .init(), scale: .init(), alpha: .premultiplied, measure: .light, light: .init(rgb: .luminance), reference: 0.18, detail: 0, origin: 0,
        spacing: 1, origin_width: 3, line_width: 1.5, above_opacity: 1, below_opacity: 1, kept_from: .infinity, saturation: 1, dim: 1, hatched_from: .infinity, hatched_span: 0, hatch_opacity: 0,
        hatch_phase: 0, hatch_duty: 0.5, hatch_filter: 0, hatch_wave: Self.hatch(pitch: 8), scale_low: 0, scale_high: 0, scale_opacity: 0)

    public static let isolation: Self = {
        var overlay = contours
        (overlay.measure, overlay.reference, overlay.origin, overlay.spacing, overlay.origin_width, overlay.line_width) = (.red, 0, 0.5, 0, 1.5, 0)
        (overlay.above_opacity, overlay.kept_from, overlay.saturation, overlay.dim, overlay.hatched_from) = (0, 0.5, 0, 0.5, 0.5)
        return overlay
    }()

    public static func hatch(pitch: Float, turn: Float = 0) -> SIMD2<Float> { SIMD2(cos(turn) - sin(turn), cos(turn) + sin(turn)) / pitch }
}
