internal import Darwin
public import Foundation
public import ImagingLayout
@unsafe @preconcurrency public import Metal
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct ColorCube: Equatable, Sendable {
    public let size: Int
    public let minimum: SIMD3<Float>
    public let maximum: SIMD3<Float>
    public let interpolation: LUTInterpolation
    fileprivate let samples: [SIMD4<Float>]
    package let bytes: Data

    public init(size: Int, samples: [SIMD3<Float>], minimum: SIMD3<Float> = .zero, maximum: SIMD3<Float> = .one, interpolation: LUTInterpolation = .tetrahedral) throws(RenderingError) {
        try Self.validate(size: size, count: samples.count, minimum: minimum, maximum: maximum)
        try RenderingError.require(samples.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }, .parameters)
        self.size = size
        self.minimum = minimum
        self.maximum = maximum
        self.interpolation = interpolation
        let rgba = samples.map { SIMD4($0, 1) }
        self.samples = rgba
        bytes = rgba.withUnsafeBytes { bytes in unsafe Data(bytes) }
    }

    public init(contentsOf url: URL, interpolation: LUTInterpolation = .tetrahedral) throws(RenderingError) {
        let failure: (NSError) -> RenderingError.Reason = { _ in .unreadableImage(url) }
        let contents = try RenderingError.bridging(as: failure) { try String(contentsOf: url, encoding: .utf8) }
        let lines = contents.split(whereSeparator: \.isNewline).lazy.map { line in line.prefix { $0 != "#" }.split(whereSeparator: \.isWhitespace) }.filter { !$0.isEmpty }
        let initial: (size: Int?, minimum: SIMD3<Float>, maximum: SIMD3<Float>, samples: [SIMD3<Float>]) = (nil, .zero, .one, [])
        let table = try RenderingError.bridging(as: failure) {
            try lines.reduce(into: initial) { state, line in
                let values = line.dropFirst()
                switch line.first {
                case "TITLE": ()
                case "LUT_3D_SIZE":
                    let declared = state.size == nil && values.count == 1 ? values.first.flatMap { Int($0) } : nil
                    state.size = try Self.required(declared, at: url)
                case "DOMAIN_MIN": state.minimum = try Self.required(Self.triple(values), at: url)
                case "DOMAIN_MAX": state.maximum = try Self.required(Self.triple(values), at: url)
                case "LUT_3D_INPUT_RANGE":
                    let bounds = values.compactMap { Float($0) }
                    let range = try Self.required(values.count == 2 && bounds.count == 2 ? (SIMD3(repeating: bounds[0]), SIMD3(repeating: bounds[1])) : nil, at: url)
                    (state.minimum, state.maximum) = range
                default: state.samples.append(try Self.required(Self.triple(line), at: url))
                }
            }
        }
        let size = try Self.required(table.size, at: url)
        try self.init(size: size, samples: table.samples, minimum: table.minimum, maximum: table.maximum, interpolation: interpolation)
    }

    fileprivate static func validate(size: Int, count: Int, minimum: SIMD3<Float>, maximum: SIMD3<Float>) throws(RenderingError) {
        try RenderingError.require(
            size > 0 && count / size / size == size && count == size * size * size && (0..<3).allSatisfy { minimum[$0].isFinite && maximum[$0].isFinite && minimum[$0] < maximum[$0] }, .parameters)
    }

    private static func required<Value>(_ value: Value?, at url: URL) throws(RenderingError) -> Value {
        switch value {
        case let held?: held
        case nil: throw RenderingError(.unreadableImage(url))
        }
    }

    private static func triple(_ tokens: some Collection<Substring>) -> SIMD3<Float>? {
        let values = tokens.compactMap { Float($0) }
        return tokens.count == 3 && values.count == 3 ? SIMD3(values[0], values[1], values[2]) : nil
    }
}

public struct ImageCubeLUT: Sendable {
    let settings: CubeLUTParameters
    let lattice: any MTLTexture

    public init(_ cube: ColorCube, on device: any MTLDevice) throws(RenderingError) {
        try self.init(size: cube.size, lattice: ImageColorTable(cube.samples, on: device), minimum: cube.minimum, maximum: cube.maximum, interpolation: cube.interpolation)
    }

    public init(size: Int, lattice: ImageColorTable, minimum: SIMD3<Float> = .zero, maximum: SIMD3<Float> = .one, interpolation: LUTInterpolation = .tetrahedral) throws(RenderingError) {
        try self.init(size: size, count: lattice.count, lattice: lattice.texture, minimum: minimum, maximum: maximum, interpolation: interpolation)
    }

    public init(_ volume: any MTLTexture, minimum: SIMD3<Float> = .zero, maximum: SIMD3<Float> = .one, interpolation: LUTInterpolation = .tetrahedral) throws(RenderingError) {
        try RenderingError.require(volume.textureType == .type3D, .textureType(.type3D))
        try RenderingError.require(volume.height == volume.width && volume.depth == volume.width, .matchingExtent)
        try RenderingError.require(volume.usage.isEmpty || volume.usage.contains(.shaderRead), .textureUsage(.shaderRead))
        try self.init(size: volume.width, count: volume.width * volume.height * volume.depth, lattice: volume, minimum: minimum, maximum: maximum, interpolation: interpolation)
    }

    private init(size: Int, count: Int, lattice: any MTLTexture, minimum: SIMD3<Float>, maximum: SIMD3<Float>, interpolation: LUTInterpolation) throws(RenderingError) {
        try ColorCube.validate(size: size, count: count, minimum: minimum, maximum: maximum)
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

    public init(_ rendering: ACESRenderingParameters, on device: any MTLDevice) throws(RenderingError) {
        try RenderingError.require((1...12).contains(rendering.nominalLength), .parameters)
        self.rendering = rendering
        texture = try ImageGPU.texture(on: device, width: 362, height: 2, format: .rgba32Float, storage: .private, usage: [.shaderRead, .shaderWrite])
        pass = ImageGPU.kernel("aces_rendering", into: texture, buffers: [.value(rendering)])
    }
}

public enum ImageColorStep: Sendable {
    case unpremultiply, premultiply, opaque, reciprocal, negativeDesaturation, pbrNeutral
    case acesFitted, gamutCheck, edgeHue, edgeSaturation, edgeValue, edgeAlpha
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
    case hlg(HLGTransferParameters, black: Float = 0)
    case acesCC(TransferParameters)
    case transferLog(LogTransferParameters)
    case gamutCompression(GamutCompressionParameters)
    case primary(PrimaryColorParameters)
    case tone(ToneGradingParameters, zones: any MTLTexture)
    case rgbCurve(RGBCurveParameters, curves: any MTLTexture)
    case hueCurve(HueCurveParameters, curves: any MTLTexture)
    case hueRange(HueRangeParameters)
    case hueWeight(HueWeightParameters)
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
    case photonNoise(PhotonNoiseParameters, density: (any MTLTexture)? = nil, size: (any MTLTexture)? = nil, gain: (any MTLTexture)? = nil)
    case grain(GrainParameters, draws: (any MTLTexture)? = nil)
    case damage(
        FilmDamageMarks, specks: (density: (any MTLTexture)?, size: (any MTLTexture)?, gain: (any MTLTexture)?) = (nil, nil, nil),
        dirt: (density: (any MTLTexture)?, size: (any MTLTexture)?, gain: (any MTLTexture)?) = (nil, nil, nil),
        blotches: (density: (any MTLTexture)?, size: (any MTLTexture)?, gain: (any MTLTexture)?) = (nil, nil, nil))
    case flicker(FlickerGain)
    case videoNoise(VideoNoiseParameters)
    case raster(VideoRasterParameters)
    case snow(VideoSnowParameters, densityCoverage: (any MTLTexture)? = nil)
    case crossColor(CrossColorParameters, lowpass: any MTLTexture)
    case brightPass(BrightPassParameters)
    case bokehDepth(BokehDepthParameters, scaleCoverage: (any MTLTexture)? = nil)
    case edgeLuma(EdgeLumaParameters)
    case pullIllumination(PullIlluminationParameters, color: any MTLTexture)
    case pullCoverage(PullCoverageParameters, color: any MTLTexture)
    case worldPosition(WorldPositionParameters)
    case difference(DifferenceParameters, reference: any MTLTexture, reach: (any MTLTexture)? = nil)
    case contours(ContoursParameters, light: any MTLTexture, above: ImageColorTable, below: ImageColorTable, burn: ImageColorTable)
    case isolation(IsolationParameters, mask: any MTLTexture, outline: ImageColorTable, hatch: ImageColorTable? = nil)

    public static func film(_ stock: FilmStock) -> Self { .film(stock.parameters) }

    var stages: [Self] {
        switch self {
        case .hlg(let parameters, let black) where black > 0:
            let peak = Double(parameters.range.peak)
            let relative = peak / 1000
            let gamma = (0.4...2).contains(relative) ? 1.2.addingProduct(0.42, log10(relative)) : 1.2 * pow(1.111, log2(relative))
            let lift = (3 * pow(Double(black) / peak, 1 / gamma)).squareRoot()
            let span = 1 - lift
            let transfer = Self.hlg(parameters)
            let decode = parameters.transfer.inverted != 0
            let (gain, offset) = decode ? (span, lift) : (1 / span, -lift / span)
            let adjust = Self.range(.init(gain: Float(gain), offset: Float(offset), low: -.infinity, high: .infinity))
            return decode ? [adjust, transfer] : [transfer, adjust]
        default: return [self]
        }
    }

    func encode() throws(RenderingError) -> (function: String, record: ImageRecord) {
        let empty = ImageRecord()
        return switch self {
        case .unpremultiply: ("unpremultiply", empty)
        case .premultiply: ("premultiply", empty)
        case .opaque: ("opaque", empty)
        case .reciprocal: ("reciprocal", empty)
        case .negativeDesaturation: ("negative_desaturation", empty)
        case .pbrNeutral: ("pbr_neutral", empty)
        case .acesFitted: ("aces_fitted", empty)
        case .gamutCheck: ("gamut_check", empty)
        case .edgeHue: ("edge_source_hue", empty)
        case .edgeSaturation: ("edge_source_saturation", empty)
        case .edgeValue: ("edge_source_value", empty)
        case .edgeAlpha: ("edge_source_alpha", empty)
        case .affine(let layout): ("affine", ImageRecord(layout))
        case .aces(let tables, let inverse):
            (inverse ? "aces_inverse" : "aces_forward", ImageRecord(ACESParameters(tables: .init(), rendering: tables.rendering, inverted: inverse ? 1 : 0), attaching: [(\.tables, tables.texture)]))
        case .cube(let lut): (lut.lattice.textureType == .type3D ? "cube3d" : "cube", ImageRecord(lut.settings, attaching: [(\.lattice, lut.lattice)]))
        case .channelCurve(let layout, let table): ("channel_curve", try Self.channelCurve(layout, table: table))
        case .channels(let layout, let source): ("channels", ImageRecord(layout, attaching: [(\.source, source)]))
        case .matte(let table): ("matte", ImageRecord(MatteParameters(), attaching: [(\.table, table.texture)]))
        case .range(let layout): ("range", ImageRecord(layout))
        case .cdl(let layout): ("cdl", ImageRecord(layout))
        case .log(let layout): ("log", ImageRecord(layout))
        case .exponent(let layout): ("exponent", ImageRecord(layout))
        case .gamma(let layout): ("transfer_gamma", ImageRecord(layout))
        case .pq(let layout): ("transfer_pq", ImageRecord(layout))
        case .hlg(let layout, _): ("transfer_hlg", ImageRecord(layout))
        case .acesCC(let layout): ("transfer_aces_cc", ImageRecord(layout))
        case .transferLog(let layout): ("transfer_log", ImageRecord(layout))
        case .gamutCompression(let layout): ("gamut_compression", ImageRecord(layout))
        case .primary(let layout): ("primary", ImageRecord(layout))
        case .tone(let layout, let zones): ("tone", ImageRecord(layout, attaching: [(\.zones, zones)]))
        case .rgbCurve(let layout, let curves): ("rgb_curve", ImageRecord(layout, attaching: [(\.curves, curves)]))
        case .hueCurve(let layout, let curves): ("hue_curve", ImageRecord(layout, attaching: [(\.curves, curves)]))
        case .hueRange(let layout): ("hue_range", ImageRecord(layout))
        case .hueWeight(let layout): ("hue_weight", ImageRecord(layout))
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
        case .photonNoise(let layout, let density, let size, let gain):
            ("photon_noise", ImageRecord(layout, attaching: [(\.hot.density.coverage, density), (\.hot.size.coverage, size), (\.hot.gain.coverage, gain)]))
        case .grain(let layout, let draws): ("grain", ImageRecord(layout, attaching: [(\.draws, draws)]))
        case .damage(let layout, let specks, let dirt, let blotches):
            (
                "damage_marks",
                ImageRecord(
                    layout,
                    attaching: [
                        (\.specks.elements.density.coverage, specks.density), (\.specks.elements.size.coverage, specks.size), (\.specks.elements.gain.coverage, specks.gain),
                        (\.dirt.elements.density.coverage, dirt.density), (\.dirt.elements.size.coverage, dirt.size), (\.dirt.elements.gain.coverage, dirt.gain),
                        (\.blotches.elements.density.coverage, blotches.density), (\.blotches.elements.size.coverage, blotches.size), (\.blotches.elements.gain.coverage, blotches.gain)
                    ])
            )
        case .flicker(let layout): ("flicker_gain", ImageRecord(layout))
        case .videoNoise(let layout): ("video_noise", ImageRecord(layout))
        case .raster(let layout): ("raster", ImageRecord(layout))
        case .snow(let layout, let densityCoverage): ("snow", try Self.varying(layout, layout.density, \.density.coverage, densityCoverage))
        case .crossColor(let layout, let lowpass): ("cross_color", ImageRecord(layout, attaching: [(\.lowpass, lowpass)]))
        case .brightPass(let layout): ("bright_pass", ImageRecord(layout))
        case .bokehDepth(let layout, let scaleCoverage): ("bokeh_depth", try Self.varying(layout, layout.radiusScale, \.radiusScale.coverage, scaleCoverage))
        case .edgeLuma(let layout): ("edge_source_luma", ImageRecord(layout))
        case .pullIllumination(let layout, let color): ("pull_illumination", ImageRecord(layout, attaching: [(\.color, color)]))
        case .pullCoverage(let layout, let color): ("pull_coverage", ImageRecord(layout, attaching: [(\.color, color)]))
        case .worldPosition(let layout): ("world_position", ImageRecord(layout))
        case .difference(let layout, let reference, let reach): ("difference", try Self.difference(layout, reference: reference, reach: reach))
        case .contours(let layout, let light, let above, let below, let burn): ("contours", try Self.contours(layout, light: light, above: above, below: below, burn: burn))
        case .isolation(let layout, let mask, let outline, let hatch): ("isolation", try Self.isolation(layout, mask: mask, outline: outline, hatch: hatch))
        }
    }

    private static func channelCurve(_ layout: ChannelCurveParameters, table: ImageColorTable) throws(RenderingError) -> ImageRecord {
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
        try RenderingError.require(valid, .parameters)
        return ImageRecord(layout, attaching: [(\.table, table.texture)])
    }

    private static func varying<T: BitwiseCopyable>(
        _ layout: T, _ number: VaryingParameters, _ field: WritableKeyPath<T, TextureTableHandle>, _ coverage: (any MTLTexture)?
    ) throws(RenderingError) -> ImageRecord {
        try RenderingError.require(number.value.isFinite && number.least.isFinite, .parameters)
        return ImageRecord(layout, attaching: [(field, coverage)])
    }

    private static func difference(_ layout: DifferenceParameters, reference: any MTLTexture, reach: (any MTLTexture)?) throws(RenderingError) -> ImageRecord {
        try RenderingError.require(
            layout.gain.isFinite && layout.midpoint.isFinite && layout.alphaBase.isFinite && layout.alphaLimit.isFinite && layout.alphaSlope.isFinite
                && (layout.scaled == 0 || (reach.map { $0.width >= 2 } ?? false && layout.low.isFinite && layout.high.isFinite && layout.low <= layout.high)), .parameters)
        return ImageRecord(layout, attaching: [(\.reference, reference), (\.reach, reach)])
    }

    private static func contours(_ layout: ContoursParameters, light: any MTLTexture, above: ImageColorTable, below: ImageColorTable, burn: ImageColorTable) throws(RenderingError) -> ImageRecord {
        try RenderingError.require(
            layout.step.isFinite && layout.step >= 0 && !layout.burnStops.isNaN && layout.saturation.isFinite && layout.dim.isFinite && layout.lineWidth.isFinite && layout.lineWidth >= 0
                && layout.zeroWidth.isFinite && layout.zeroWidth >= 0 && (0...1).contains(layout.lineOpacity.x) && (0...1).contains(layout.lineOpacity.y)
                && hatches(layout.hatchGeometry, pitch: layout.hatchPitch) && (0...1).contains(layout.burnOpacity) && layout.referenceLight.isFinite && layout.referenceLight > 0, .parameters)
        return ImageRecord(layout, attaching: [(\.light, light), (\.above, above.texture), (\.below, below.texture), (\.burn, burn.texture)])
    }

    private static func isolation(_ layout: IsolationParameters, mask: any MTLTexture, outline: ImageColorTable, hatch: ImageColorTable?) throws(RenderingError) -> ImageRecord {
        try RenderingError.require(
            layout.saturation.isFinite && layout.dim.isFinite && layout.lineWidth.isFinite && layout.lineWidth >= 0 && (0...1).contains(layout.outlineOpacity)
                && hatches(layout.hatchGeometry, pitch: layout.hatchPitch) && (0...1).contains(layout.hatchOpacity) && (layout.hatchOpacity == 0 || hatch != nil) && layout.boundary.isFinite,
            .parameters)
        return ImageRecord(layout, attaching: [(\.mask, mask), (\.outline, outline.texture), (\.hatch, hatch?.texture)])
    }

    private static func hatches(_ geometry: HatchGeometry, pitch: Float) -> Bool {
        pitch.isFinite && pitch >= 0 && geometry.turn.isFinite && geometry.phase.isFinite && (0...1).contains(geometry.duty) && geometry.filterWidth >= 0
    }
}
