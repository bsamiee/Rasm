public import Encoding
public import ImagingLayout
@unsafe @preconcurrency public import Metal

// --- [MODELS] --------------------------------------------------------------------------

public struct ImageCubeLUT: Sendable {
    let settings: CubeLUTParameters
    let lattice: ImageColorTable

    public init(
        size: Int, lattice: ImageColorTable, minimum: SIMD3<Float> = .zero, maximum: SIMD3<Float> = .one, interpolation: LUTInterpolation = .tetrahedral
    ) throws(DomainError<MetalPipelineReason>) {
        try ImageGPU.require(
            (2...1_290).contains(size) && lattice.count == size * size * size && (0..<3).allSatisfy { minimum[$0].isFinite && maximum[$0].isFinite && minimum[$0] < maximum[$0] }, "Cube LUT",
            "Provide exactly size³ lattice samples, red varying fastest, and an increasing finite input domain for each channel")
        self.lattice = lattice
        settings = .init(
            interpolation: interpolation, size: UInt32(size), domainMinimum: .init(x: minimum.x, y: minimum.y, z: minimum.z), domainMaximum: .init(x: maximum.x, y: maximum.y, z: maximum.z),
            lattice: .init())
    }
}

public struct ImageAcesTables: Sendable {
    public let texture: any MTLTexture
    public let pass: Pass
    let rendering: ACESRenderingParameters

    public init(_ rendering: ACESRenderingParameters, on device: any MTLDevice) throws(DomainError<MetalPipelineReason>) {
        try ImageGPU.require((1...12).contains(rendering.nominalLength), "ACES tables", "Provide the rendering transform's nominal hue samples")
        self.rendering = rendering
        texture = try ImageGPU.texture(on: device, width: 363, height: 3, format: .rgba32Float, storage: .private, usage: [.shaderRead, .shaderWrite])
        pass = ImageGPU.kernel("aces_rendering", into: texture, buffers: [.value(rendering)])
    }
}

public enum ImageColorStep: Sendable {
    case unpremultiply, premultiply, opaque, reciprocal, negativeDesaturation, pbrNeutral
    case acesFitted, edgeHue, edgeSaturation, edgeValue, edgeAlpha
    case affine(AffineColorParameters)
    case aces(ImageAcesTables, inverse: Bool = false)
    case cube(ImageCubeLUT)
    case channelCurve(ChannelCurveParameters, table: ImageColorTable)
    case channels(ChannelsParameters, secondary: (any MTLTexture)? = nil)
    case matte(ImageColorTable)
    case range(ColorRangeParameters)
    case cdl(CDLParameters)
    case log(LogParameters)
    case exponent(ExponentParameters)
    case gamma(GammaTransferParameters)
    case pq(PQTransferParameters)
    case hlg(HLGTransferParameters)
    case acesCC(TransferParameters)
    case transferLog(LogTransferParameters)
    case gamutCompression(GamutCompressionParameters)
    case primary(PrimaryColorParameters)
    case tone(ToneGradingParameters, zones: any MTLTexture)
    case rgbCurve(RGBCurveParameters, curves: any MTLTexture)
    case hueCurve(HueCurveParameters, curves: any MTLTexture)
    case hueRange(HueRangeParameters)
    case wheels(ColorWheelParameters)
    case ramp(ColorRampParameters, colors: any MTLTexture, opacity: (any MTLTexture)? = nil)
    case sigmoid(SigmoidToneCurveParameters)
    case segmented(SegmentedToneCurveParameters)
    case drago(DragoToneCurveParameters, statistic: (any MTLTexture)? = nil)
    case reinhard(ToneCurveParameters)
    case extendedReinhard(ExtendedReinhardToneCurveParameters, statistic: (any MTLTexture)? = nil)
    case hable(HableToneCurveParameters, statistic: (any MTLTexture)? = nil)
    case eetf(EETFParameters)
    case photoreceptor(PhotoreceptorParameters, logMean: any MTLTexture, logMaximum: any MTLTexture, logMinimum: any MTLTexture, meanColor: any MTLTexture)
    case film(FilmParameters)
    case roundValues(UniformQuantizationParameters)
    case orderedDither(UniformQuantizationParameters, thresholds: any MTLTexture)
    case whiteNoiseDither(UniformQuantizationParameters)
    case blueNoiseDither(UniformQuantizationParameters, thresholds: any MTLTexture)
    case posterize(PosterizationParameters, thresholds: any MTLTexture)
    case photonNoise(PhotonNoiseParameters)
    case grain(GrainParameters, draws: any MTLTexture)
    case raster(VideoRasterParameters)
    case snow(VideoSnowParameters)
    case crossColor(CrossColorParameters, lowpass: any MTLTexture)
    case brightPass(BrightPassParameters)
    case bokehDepth(BokehDepthParameters)
    case edgeLuma(EdgeLumaParameters)
    case sharpen(SharpenParameters, laplacian: any MTLTexture, rise: (any MTLTexture)? = nil)
    case pullIllumination(PullIlluminationParameters, color: any MTLTexture)
    case pullCoverage(PullCoverageParameters, color: any MTLTexture)
    case worldPosition(WorldPositionParameters)

    func encode() throws(DomainError<MetalPipelineReason>) -> (function: String, record: ImageRecord) {
        let empty = ImageRecord()
        return switch self {
        case .unpremultiply: ("unpremultiply", empty)
        case .premultiply: ("premultiply", empty)
        case .opaque: ("opaque", empty)
        case .reciprocal: ("reciprocal", empty)
        case .negativeDesaturation: ("negative_desaturation", empty)
        case .pbrNeutral: ("pbr_neutral", empty)
        case .acesFitted: ("aces_fitted", empty)
        case .edgeHue: ("edge_source_hue", empty)
        case .edgeSaturation: ("edge_source_saturation", empty)
        case .edgeValue: ("edge_source_value", empty)
        case .edgeAlpha: ("edge_source_alpha", empty)
        case .affine(let layout): ("affine", ImageRecord(layout))
        case .aces(let tables, let inverse): ("aces", ImageRecord(ACESParameters(tables: .init(), rendering: tables.rendering, inverted: inverse ? 1 : 0), attaching: [(\.tables, tables.texture)]))
        case .cube(let lut): ("cube", ImageRecord(lut.settings, attaching: [(\.lattice, lut.lattice.texture)]))
        case .channelCurve(let layout, let table): ("channel_curve", try Self.channelCurve(layout, table: table))
        case .channels(let layout, let source): ("channels", ImageRecord(layout, attaching: [(\.source, source)]))
        case .matte(let table): ("matte", ImageRecord(MatteParameters(), attaching: [(\.table, table.texture)]))
        case .range(let layout): ("range", ImageRecord(layout))
        case .cdl(let layout): ("cdl", ImageRecord(layout))
        case .log(let layout): ("log", ImageRecord(layout))
        case .exponent(let layout): ("exponent", ImageRecord(layout))
        case .gamma(let layout): ("transfer_gamma", ImageRecord(layout))
        case .pq(let layout): ("transfer_pq", ImageRecord(layout))
        case .hlg(let layout): ("transfer_hlg", ImageRecord(layout))
        case .acesCC(let layout): ("transfer_aces_cc", ImageRecord(layout))
        case .transferLog(let layout): ("transfer_log", ImageRecord(layout))
        case .gamutCompression(let layout): ("gamut_compression", ImageRecord(layout))
        case .primary(let layout): ("primary", ImageRecord(layout))
        case .tone(let layout, let zones): ("tone", ImageRecord(layout, attaching: [(\.zones, zones)]))
        case .rgbCurve(let layout, let curves): ("rgb_curve", ImageRecord(layout, attaching: [(\.curves, curves)]))
        case .hueCurve(let layout, let curves): ("hue_curve", ImageRecord(layout, attaching: [(\.curves, curves)]))
        case .hueRange(let layout): ("hue_range", ImageRecord(layout))
        case .wheels(let layout): ("wheels", ImageRecord(layout))
        case .ramp(let layout, let colors, let opacity): ("ramp", ImageRecord(layout, attaching: [(\.colors, colors), (\.opacity, opacity)]))
        case .sigmoid(let layout): ("tone_curve_sigmoid", ImageRecord(layout))
        case .segmented(let layout): ("tone_curve_segmented", ImageRecord(layout))
        case .drago(let layout, let statistic): ("tone_curve_drago", ImageRecord(layout, attaching: [(\.statistic, statistic)]))
        case .reinhard(let layout): ("tone_curve_reinhard", ImageRecord(layout))
        case .extendedReinhard(let layout, let statistic): ("tone_curve_reinhard_extended", ImageRecord(layout, attaching: [(\.statistic, statistic)]))
        case .hable(let layout, let statistic): ("tone_curve_hable", ImageRecord(layout, attaching: [(\.statistic, statistic)]))
        case .eetf(let layout): ("eetf", ImageRecord(layout))
        case .photoreceptor(let layout, let mean, let maximum, let minimum, let color):
            ("photoreceptor", ImageRecord(layout, attaching: [(\.logMean, mean), (\.logMaximum, maximum), (\.logMinimum, minimum), (\.meanColor, color)]))
        case .film(let layout): ("film", ImageRecord(layout))
        case .roundValues(let layout): ("uniform_rounding", ImageRecord(layout))
        case .orderedDither(let layout, let thresholds): ("uniform_ordered", ImageRecord(layout, attaching: [(\.dither.thresholds, thresholds)]))
        case .whiteNoiseDither(let layout): ("uniform_white_noise", ImageRecord(layout))
        case .blueNoiseDither(let layout, let thresholds): ("uniform_blue_noise", ImageRecord(layout, attaching: [(\.dither.thresholds, thresholds)]))
        case .posterize(let layout, let thresholds): ("posterized", ImageRecord(layout, attaching: [(\.thresholds, thresholds)]))
        case .photonNoise(let layout): ("photon_noise", ImageRecord(layout))
        case .grain(let layout, let draws): ("grain", ImageRecord(layout, attaching: [(\.draws, draws)]))
        case .raster(let layout): ("raster", ImageRecord(layout))
        case .snow(let layout): ("snow", ImageRecord(layout))
        case .crossColor(let layout, let lowpass): ("cross_color", ImageRecord(layout, attaching: [(\.lowpass, lowpass)]))
        case .brightPass(let layout): ("bright_pass", ImageRecord(layout))
        case .bokehDepth(let layout): ("bokeh_depth", ImageRecord(layout))
        case .edgeLuma(let layout): ("edge_source_luma", ImageRecord(layout))
        case .sharpen(let layout, let laplacian, let rise): ("sharpen", ImageRecord(layout, attaching: [(\.laplacian, laplacian), (\.rise, rise)]))
        case .pullIllumination(let layout, let color): ("pull_illumination", ImageRecord(layout, attaching: [(\.color, color)]))
        case .pullCoverage(let layout, let color): ("pull_coverage", ImageRecord(layout, attaching: [(\.color, color)]))
        case .worldPosition(let layout): ("world_position", ImageRecord(layout))
        }
    }

    private static func channelCurve(_ layout: ChannelCurveParameters, table: ImageColorTable) throws(DomainError<MetalPipelineReason>) -> ImageRecord {
        let length = Int(layout.length)
        let valid =
            switch layout.flags.rawValue {
            case ChannelCurveFlags.halfDomain.rawValue: table.count == Int(UInt16.max) + 1
            case ChannelCurveFlags.inverted.rawValue:
                length >= 2 && length == table.count
                    && [layout.red, layout.green, layout.blue].allSatisfy { (span: MonotonicSpan) in
                        let start = Int(span.start)
                        let end = Int(span.end)
                        return start >= 0 && end > start && end < length
                    }
            case 0: length >= 2 && length == table.count
            default: false
            }
        try ImageGPU.require(valid, "Channel LUT", "Provide a table matching the curve domain and its monotonic bounds")
        return ImageRecord(layout, attaching: [(\.table, table.texture)])
    }
}
