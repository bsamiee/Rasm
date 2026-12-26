internal import Color
internal import Darwin
public import ImagingLayout
public import ShadingLayout
internal import simd

// --- [GRADING] -------------------------------------------------------------------------

extension AffineColorParameters { public static let neutral = Self(matrix: .identity) }

extension ColorRangeParameters { public static let neutral = Self(gain: 1, offset: 0, low: -.infinity, high: .infinity) }

extension CDLParameters {
    public static let neutral = Self(forward: 1, clamps: 0, slope: .init(.one), offset: .init(.zero), power: .init(.one), saturation: 1, luma: .init(Gamut.sRGB.luminanceWeights))
}

extension ExponentParameters { public static let neutral = Self(monCurve: 0, mirror: 1, passthrough: 0, forward: 1, power: .init(.one), offset: .init(.zero)) }

extension PrimaryColorParameters {
    public static let neutral = Self(
        offset: .init(.zero), anchor: 0, scale: .init(.one), black: 0, white: 1, power: .init(.one), luminance: .init(Gamut.sRGB.luminanceWeights), saturation: 1, vibrance: 0, clampBlack: -.infinity,
        clampWhite: .infinity, lift: .init(.zero), preserveHue: 0)
}

extension ColorWheelParameters {
    public static let neutral = Self(
        global: .init(.one), shadows: .init(.one), midtones: .init(.one), highlights: .init(.one), shadowsEnd: 0.3, highlightsStart: 0.55, highlightsEnd: 1,
        luminance: .init(Gamut.sRGB.luminanceWeights), saturation: .init(.one))
}

extension GradingStyleParameters {
    public static let log = Self(saturationScale: 4, style: .log, encoding: .init())
    public static let video = Self(saturationScale: 1.25, style: .video, encoding: .init())
    public static let linear: Self = {
        let shift: Float = -0.000157849851665374
        return Self(saturationScale: 1.4, style: .linear, encoding: LogCurveParameters(log2Slope: 1, logSideOffset: -log2(0.18 + shift), linearSideOffset: shift, below: 0.0041318374739483946))
    }()
}

extension HueWeightParameters {
    public static let neutral = Self(center: .init(.zero), width: .init(SIMD3(repeating: .infinity)), softness: .init(.zero), style: .video, luminance: .init(Gamut.sRGB.luminanceWeights))
}

extension HueRangeParameters { public static let neutral = Self(within: .neutral, shift: 0, saturation: 1, gain: 1, tint: .zero, isolated: 0) }

extension ToneGradingParameters { public static let neutral = Self(zones: .init(), style: .video, zoneCount: 0) }

extension RGBCurveParameters { public static let standard = Self(curves: .init(), style: .video, preserveHue: 1) }

extension HueCurveParameters { public static let standard = Self(curves: .init(), style: .video, luminance: .init(Gamut.sRGB.luminanceWeights)) }

extension ColorRampParameters { public static let standard = Self(luminance: .init(Gamut.sRGB.luminanceWeights), offset: 0, darkest: 0, lightest: 1, colors: .init(), opacity: .init()) }

extension ChannelsParameters { public static let neutral = Self(source: .init(), red: .inputRed, green: .inputGreen, blue: .inputBlue, alpha: .inputAlpha) }

extension ChannelCurveParameters {
    public init(_ table: ImageColorTable, domain: ClosedRange<Float> = 0...1) {
        self.init(
            table: .init(), domainMinimum: .init(SIMD3(repeating: domain.lowerBound)), domainMaximum: .init(SIMD3(repeating: domain.upperBound)), red: .init(), green: .init(), blue: .init(),
            length: UInt32(table.count), flags: [], hueAdjust: 0)
    }
}

extension GamutCompressionParameters {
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

extension LogCurveParameters {
    public static let acescct = Self(log2Slope: 1 / 17.52, logSideOffset: 9.72 / 17.52, below: 0.0078125)

    public init(log2Slope: Float, logSideOffset: Float, linearSideSlope: Float = 1, linearSideOffset: Float = 0, below knee: Float? = nil) {
        let slope = knee.map { (knee: Float) -> Float in
            let light: Float = linearSideSlope * knee + linearSideOffset
            return log2Slope * linearSideSlope / (light * Float(M_LN2))
        }
        self.init(
            log2Slope: .init(SIMD3(repeating: log2Slope)), logSideOffset: .init(SIMD3(repeating: logSideOffset)), linearSideSlope: .init(SIMD3(repeating: linearSideSlope)),
            linearSideOffset: .init(SIMD3(repeating: linearSideOffset)), hasCamera: knee == nil ? 0 : 1, linearSideBreak: .init(SIMD3(repeating: knee ?? 0)),
            linearSlope: .init(SIMD3(repeating: slope ?? 0)))
    }
}

extension DynamicRangeParameters { public static let standard = Self(white: 203, peak: 1000) }

extension LogParameters { public static let standard = Self(curve: .acescct, inverted: 0) }

extension GammaTransferParameters { public static let standard = Self(transfer: .init(inverted: 0), exponent: 2.4, offset: 0.055) }

extension PQTransferParameters { public static let standard = Self(transfer: .init(inverted: 0), range: .standard) }

extension HLGTransferParameters { public static let standard = Self(transfer: .init(inverted: 0), range: .standard, luminance: .init(Gamut.rec2020.luminanceWeights), black: 0) }

extension LogTransferParameters {
    public static let standard = Self(transfer: .init(inverted: 0), curve: .acescct, hasLowerSegment: 0, lower: .logarithmic, joint: 0, below: .acescct, scale: 1, shift: 0, exponent: 1)
}

// --- [TONE_CURVES] ---------------------------------------------------------------------

extension ToneCurveParameters {
    public static let standard = Self(preserveHue: 1)

    public init(preserveHue: Float, isInverted: Bool = false) { self.init(preserveHue: preserveHue, inverted: isInverted ? 1 : 0) }
}

extension PeakToneCurveParameters { public static let standard = Self(toneCurve: .standard, middleGray: 0.18, shownGray: 0.18, contrast: 1, peak: 1) }

extension SigmoidToneCurveParameters {
    public static let standard = Self(contrast: 1.5)

    public init(contrast: Float, skew: Float = 0, black: Float = 0.000152, white: Float = 1, middleGray: Float = 0.18, preserveHue: Float = 1) {
        let (gray, target, floor) = (Double(middleGray), Double(white), Double(black))
        let paper = pow(5, -Double(skew))
        let response = pow(gray / target, 1 / paper)
        let slope = Double(contrast) * (1 - gray) / (1 - response)
        let film = slope / paper
        let fog: Double = pow(floor / target, 1 / paper)
        let compression: Double = log1p(-fog) - log1p(-response)
        let shift: Double = log(gray / floor) / slope + compression / film
        self.init(toneCurve: .init(preserveHue: preserveHue), white: white, offset: black > 0 ? Float(gray / expm1(shift)) : 0, exponent: Float(film), skew: Float(paper), middleGray: middleGray)
    }
}

extension SegmentedToneCurveParameters {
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
        self.init(toneCurve: .init(preserveHue: preserveHue), toe: SIMD2(toe, lift), shoulder: shoulder, end: white * (1 + 2 * overshoot), top: 1 + 0.5 * overshoot, gamma: gamma, white: white)
    }
}

extension DragoToneCurveParameters { public static let standard = Self(statistic: .init(), toneCurve: .standard, white: 11.2, bias: 0.85, scale: 1) }

extension ExtendedReinhardToneCurveParameters { public static let standard = Self(statistic: .init(), toneCurve: .standard, white: 11.2) }

extension HableToneCurveParameters { public static let standard = Self(statistic: .init(), toneCurve: .standard, white: 11.2, a: 0.15, b: 0.5, c: 0.1, d: 0.2, e: 0.02, f: 0.3) }

extension EETFParameters { public static let standard = Self(source: 4000, peak: 1000, black: 0, kneeOffset: 0.5, signal: .standard) }

extension PhotoreceptorParameters {
    public static let standard = Self(
        intensity: 0, hasContrast: 0, contrast: 0, light: 0, chromatic: 0, luminance: .init(Gamut.sRGB.luminanceWeights), logMean: .init(), logMaximum: .init(), logMinimum: .init(), meanColor: .init()
    )
}

// --- [QUANTIZATION] --------------------------------------------------------------------

extension QuantizationParameters {
    public static let standard = Self(maxCode: 255, amount: 1, evenness: 1, keptHue: 0, curve: .linear, mixture: 0, dither: .init(.sequence))
    public static let posterized = Self(maxCode: 5, amount: 0, evenness: 0, keptHue: 0, curve: .linear, mixture: 0, dither: .init(.dispersed))
}

// --- [FILM] ----------------------------------------------------------------------------

extension PhotonNoiseParameters {
    public static let standard = Self(
        hot: .init(), size: 1 / 1080, row: 0, shot: 0.046875 * 0.046875, read: 0.0015 * 0.0015, mix: .channels(0.65), luminance: .init(Gamut.sRGB.luminanceWeights),
        seed: .init(seed: 0, period: 0, stream: Self.self), defectWeights: .zero, defectCrosstalk: 0, defectSoftness: 0, window: .init())
}

extension PictureGrain {
    public init(_ stock: FilmStockCode, pixelMicrometers: Float, amount: SIMD3<Float> = .one, chroma: Float = 1, origin: GridOrigin = .init(), seed: UInt32 = 0, frame: UInt32 = 0) {
        self.init(
            scan: .init(),
            grain: .init(format: .init(pixel: pixelMicrometers, stage: .camera), origin: origin, seed: .init(seed: Int32(bitPattern: seed), period: frame, stream: Self.self), amount: .init(amount)),
            stock: stock, chroma: chroma)
    }
}

extension PictureDamage {
    public init(
        _ stock: FilmStockCode, pixelMicrometers: Float, frameMicrometers: SIMD2<Float>, pitchMicrometers: Float, index: UInt32, origin: GridOrigin = .init(), defocus: Float = 0,
        lamp: SIMD2<Float> = .zero, fading: SIMD3<Float> = .zero, unevenness: (amount: Float, size: Float) = (0, 1), seed: UInt32 = 0
    ) {
        self.init(
            damage: .init(
                format: .init(pixel: pixelMicrometers, stage: .print), origin: origin, frame: frameMicrometers, pitch: pitchMicrometers, index: index, defocus: defocus, lamp: lamp,
                fading: .init(fading), unevenness: unevenness.amount, unevennessSize: unevenness.size, seed: .init(seed: Int32(bitPattern: seed), period: 0, stream: Self.self), populations: 0),
            stock: stock)
    }
}

extension FlickerStops {
    public static let standard = Self(
        depth: 0.03, position: 0, octaves: .init(detail: 1, roughness: 0.5, lacunarity: 2, damping: 0, advection: 0, turn: 0), seed: .init(seed: 0, period: 0, stream: Self.self))
}

// --- [LIGHT] ---------------------------------------------------------------------------

extension BrightPassParameters { public static let standard = Self(threshold: 0.65, knee: 0.15) }

extension EdgeLumaParameters { public static let standard = Self(luminance: .init(Gamut.sRGB.luminanceWeights)) }

extension LensFocus {
    public init(focalLength: Float = 0, fNumber: Float = 0, sensorHeight: Float = 0, at distance: Double) {
        let nearest = Float(distance)
        self.init(focalLength: focalLength, fNumber: fNumber, sensorHeight: sensorHeight, distance: nearest, residual: Float(distance - Double(nearest)))
    }
}

extension DefocusRadius {
    public init(focus: LensFocus, scale: Float = 1, least: Float = 0, limit: Float, projection: ProjectionParameters = .init(), normal: SIMD3<Float> = .zero) {
        self.init(scale: .init(coverage: .init(), value: scale, least: least), focus: focus, limit: limit, projection: projection, normal: PackedFloat3(normal))
    }
}

extension WorldPositionParameters { public init(camera: CameraParameters) { self.init(camera: camera, axes: .identity) } }

// --- [OVERLAYS] ------------------------------------------------------------------------

extension DifferenceParameters {
    public static let standard = Self(reference: .init(), reach: .init(), gain: 1, low: 0, high: 0, floor: 0, midpoint: 0.5, alphaBase: 1, alphaLimit: 1, alphaSlope: 0, scaled: 0, pad: 0)
}

extension OverlayParameters {
    public static let contours = Self(
        field: .init(), above: .init(), below: .init(), hatch: .init(), luminance: .init(Gamut.sRGB.luminanceWeights), reference: 0.18, origin: 0, spacing: 1, originWidth: 3, lineWidth: 1.5,
        aboveOpacity: 1, belowOpacity: 1, keptFrom: .infinity, saturation: 1, dim: 1, hatchedFrom: .infinity, hatchOpacity: 0, hatchPhase: 0, hatchDuty: 0.5, hatchFilter: 0,
        hatchWave: Self.hatch(pitch: 8))
    public static let isolation = Self(
        field: .init(), above: .init(), below: .init(), hatch: .init(), luminance: .init(Gamut.sRGB.luminanceWeights), reference: 0, origin: 0.5, spacing: 0, originWidth: 1.5, lineWidth: 0,
        aboveOpacity: 0, belowOpacity: 1, keptFrom: 0.5, saturation: 0, dim: 0.5, hatchedFrom: 0.5, hatchOpacity: 0, hatchPhase: 0, hatchDuty: 0.5, hatchFilter: 0, hatchWave: Self.hatch(pitch: 8))

    public static func hatch(pitch: Float, turn: Float = 0) -> SIMD2<Float> { SIMD2(cos(turn) - sin(turn), cos(turn) + sin(turn)) / pitch }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SeedParameters {
    package init(seed: Int32, period: UInt32, stream: Any.Type) {
        self.init(seed: seed, period: period, stream: String(reflecting: stream).utf8.reduce(2_166_136_261) { key, byte in (key ^ UInt32(byte)) &* 16_777_619 })
    }
}

extension PackedFloat3 { package init(_ value: SIMD3<Float>) { self.init(x: value.x, y: value.y, z: value.z) } }

extension PackedFloat4x4 { fileprivate static let identity = Self(rows: (SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(0, 0, 0, 1))) }

extension SIMD4<Float> { fileprivate static func channels(_ share: Float) -> Self { Self(share.squareRoot(), share.squareRoot(), share.squareRoot(), (1 - share).squareRoot()) } }
