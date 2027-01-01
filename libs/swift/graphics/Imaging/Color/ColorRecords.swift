public import Color
internal import Containers
internal import Darwin
public import ImagingLayout
public import ParametersLayout
internal import Rendering
public import ShadingLayout
public import simd

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LIGHT]

extension packed_float3 {
    static let luminance = Self(Gamut.sRGB.luminanceWeights)

    public init(oklab color: PerceptualColor) { self.init(SIMD3<Float>(color.oklab)) }
}

extension imaging_light_weights { public init(_ weights: SIMD3<Float>) { self.init(rgb: .init(weights)) } }

extension imaging_edge_source { public init(_ measure: imaging_measure) { self.init(measure: measure, light: .init(rgb: .luminance)) } }

extension shading_color_gamut {
    public init(_ gamut: Gamut) {
        func packed(_ matrix: simd_double3x3) -> packed_float3x3 { .init(c0: .init(SIMD3<Float>(matrix[0])), c1: .init(SIMD3<Float>(matrix[1])), c2: .init(SIMD3<Float>(matrix[2]))) }
        self.init(to_xyz: packed(gamut.toXYZ), from_xyz: packed(gamut.fromXYZ))
    }
}

// --- [GRADING]

extension imaging_affine {
    public init(_ matrix: simd_double3x3, offset: SIMD3<Float> = .zero) {
        func column(_ index: Int) -> SIMD4<Float> { SIMD4(SIMD3<Float>(matrix[index]), 0) }
        self.init(matrix: .init(rows: (column(0), column(1), column(2), SIMD4(offset, 1))))
    }

    public init(from source: Gamut, to target: Gamut) { self.init(source.conversion(to: target)) }

    public init(from source: shading_color_gamut, to target: shading_color_gamut, scale: Float = 1) {
        func wide(_ matrix: packed_float3x3) -> simd_double3x3 {
            func column(_ value: packed_float3) -> SIMD3<Double> { SIMD3(Double(value.x), Double(value.y), Double(value.z)) }
            return simd_double3x3(column(matrix.c0), column(matrix.c1), column(matrix.c2))
        }
        self.init(wide(target.from_xyz) * wide(source.to_xyz) * Double(scale))
    }
}

extension imaging_cube {
    init(size: Int, minimum: SIMD3<Float>, maximum: SIMD3<Float>, interpolation: imaging_lut_interpolation, keptTone: Float, keptColor: Float, isExtended: Bool) {
        self.init(
            interpolation: interpolation, size: UInt32(size), domain_minimum: .init(minimum), domain_maximum: .init(maximum), lattice: .init(), volume: .init(), kept_tone: keptTone,
            kept_color: keptColor, extended: isExtended ? 1 : 0, reserved: 0)
    }
}

extension imaging_gamut_compression {
    public init(threshold: SIMD3<Float>, limit: SIMD3<Float>, power: Float, inverted: Bool = false) {
        let start = SIMD3<Double>(threshold)
        let span = SIMD3<Double>(limit) - start
        let exponent = Double(power)
        let raised: SIMD3<Double> = pow((SIMD3<Double>.one - start) / span, SIMD3<Double>(repeating: -exponent))
        let divisor: SIMD3<Double> = pow(raised - 1, SIMD3<Double>(repeating: 1 / exponent))
        self.init(threshold: .init(threshold), scale: .init(SIMD3<Float>(span / divisor)), power: power, inverted: inverted ? 1 : 0)
    }
}

extension imaging_quantized { public static let standard = Self(max_code: 255, amount: 1, evenness: 1, kept_hue: 0, curve: .linear, mixture: 0, dither: .init(.sequence)) }

extension imaging_photoreceptor {
    public static let standard = Self(
        intensity: 0, has_contrast: 0, contrast: 0, light: 0, chromatic: 0, luminance: .luminance, log_mean: .init(), log_maximum: .init(), log_minimum: .init(), mean_color: .init())
}

// --- [TRANSFERS]

extension shading_log_curve {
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

extension shading_dynamic_range { public static let standard = Self(white: 203, peak: 1000) }

extension shading_transfer {
    public static let linear = Self()
    public static let sRGB = power(2.4, offset: 0.055)

    public static func power(_ exponent: Float, offset: Float = 0, below: shading_transfer_below = .mirrored) -> Self {
        linear.with { curve in (curve.law, curve.below, curve.exponent, curve.offset) = (.power, below, .init(SIMD3(repeating: exponent)), .init(SIMD3(repeating: offset))) }
    }

    public static func logarithmic(_ logarithm: shading_log_curve, below: shading_transfer_below = .continued) -> Self {
        linear.with { curve in (curve.law, curve.below, curve.logarithm) = (.logarithmic, below, logarithm) }
    }

    public static func pq(_ range: shading_dynamic_range = .standard) -> Self { linear.with { curve in (curve.law, curve.range) = (.pq, range) } }

    public static func hlg(_ range: shading_dynamic_range = .standard, black: Float = 0, luminance: SIMD3<Float> = Gamut.rec2020.luminanceWeights) -> Self {
        linear.with { curve in (curve.law, curve.range, curve.black, curve.luminance) = (.hlg, range, black, .init(luminance)) }
    }
}

// --- [OVERLAYS]

extension imaging_difference_settings {
    public static let standard = Self(reference: .init(), reach: .init(), gain: 1, low: 0, high: 0, floor: 0, midpoint: 0.5, alpha_base: 1, alpha_limit: 1, alpha_slope: 0, scaled: 0, pad: 0)
}

extension imaging_overlay {
    public static func contours(
        of measure: imaging_measure = .light, reference: Float = 0.18, origin: Float = 0, spacing: Float = 1, width: Float = 1.5, originWidth: Float? = nil, opacity: Float = 1,
        aboveOpacity: Float? = nil, detail: Bool = false, alpha: shading_color_alpha = .premultiplied, light: SIMD3<Float> = Gamut.sRGB.luminanceWeights
    ) -> Self {
        Self(
            field: .init(), above: .init(), below: .init(), hatch: .init(), scale: .init(), alpha: alpha, measure: measure, light: .init(light), reference: reference, detail: detail ? 1 : 0,
            origin: origin, spacing: spacing, origin_width: originWidth ?? 2 * width, line_width: width, above_opacity: aboveOpacity ?? opacity, below_opacity: opacity, kept_from: .infinity,
            saturation: 1, dim: 1, hatched_from: .infinity, hatched_span: 0, hatch_opacity: 0, hatch_phase: 0, hatch_duty: 0.5, hatch_filter: 0, hatch_wave: Self.hatch(), scale_low: 0, scale_high: 0,
            scale_opacity: 0)
    }

    public static func isolation(of measure: imaging_measure = .red, at level: Float = 0.5, width: Float = 1.5, opacity: Float = 1, saturation: Float = 0, dim: Float = 0.5) -> Self {
        contours(of: measure, reference: 0, origin: level, spacing: 0, width: 0, originWidth: width, opacity: opacity, aboveOpacity: 0).with { drawn in
            (drawn.kept_from, drawn.hatched_from, drawn.saturation, drawn.dim) = (level, level, saturation, dim)
        }
    }

    public static func hatch(pitch: Float = 8, turn: Float = 0) -> SIMD2<Float> {
        let (x, y) = (cos(turn), sin(turn))
        return SIMD2(x - y, x + y) / pitch
    }

    public consuming func hatched(from level: Float? = nil, span: Float = 0, opacity: Float = 1, wave: SIMD2<Float>? = nil, duty: Float? = nil, phase: Float = 0, filter: Float = 0) -> Self {
        (hatched_from, hatched_span, hatch_opacity) = (level ?? origin, span, opacity)
        (hatch_wave, hatch_duty, hatch_phase, hatch_filter) = (wave ?? hatch_wave, duty ?? hatch_duty, phase, filter)
        return self
    }

    public consuming func scaled(from low: Float, to high: Float, opacity: Float = 1) -> Self {
        (scale_low, scale_high, scale_opacity) = (low, high, opacity)
        return self
    }
}
