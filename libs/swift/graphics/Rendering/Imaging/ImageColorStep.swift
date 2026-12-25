internal import Darwin
public import Foundation
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import ShadingLayout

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
        let failure: (NSError) -> RenderingError = { _ in .unreadableImage(url) }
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
        case nil: throw RenderingError.unreadableImage(url)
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
    public let passes: [Pass]
    let rendering: ACESRenderingParameters

    public init(_ rendering: ACESRenderingParameters, on device: any MTLDevice) throws(RenderingError) {
        try RenderingError.require((1...12).contains(rendering.nominalLength), .parameters)
        self.rendering = rendering
        texture = try ImageGPU.texture(on: device, width: 362, height: 2, format: .rgba32Float, storage: .private, usage: [.shaderRead, .shaderWrite])
        passes = [ImageGPU.kernel("aces_rendering", into: texture, buffers: [.value(rendering)])]
    }
}

public protocol ColorRecord: ShaderRecord { static var alpha: ImageColorProgram.Alpha { get } }

extension ColorRecord {
    public static var library: Pass.Library { .rendering }
    public static var alpha: ImageColorProgram.Alpha { .straight }
}

public struct ImageColorStep: Sendable {
    struct Stage: Sendable {
        let function: String
        let record: ImageRecord
        let alpha: (input: ImageColorProgram.Alpha, output: ImageColorProgram.Alpha)
    }

    let stages: [Stage]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ImageColorStep {
    public static let premultiply = Self(calling: "premultiply", alpha: (.straight, .premultiplied))
    public static let unpremultiply = Self(calling: "unpremultiply", alpha: (.premultiplied, .straight))
    public static let opaque = Self(calling: "opaque")
    public static let reciprocal = Self(calling: "reciprocal")
    public static let negativeDesaturation = Self(calling: "negative_desaturation")
    public static let pbrNeutral = Self(calling: "pbr_neutral")
    public static let acesFitted = Self(calling: "aces_fitted")
    public static let gamutCheck = Self(calling: "gamut_check")
    public static let edgeHue = Self(calling: "edge_source_hue")
    public static let edgeSaturation = Self(calling: "edge_source_saturation")
    public static let edgeValue = Self(calling: "edge_source_value")
    public static let edgeAlpha = Self(calling: "edge_source_alpha")

    public init<Record: ColorRecord & BitwiseCopyable>(_ record: Record, function: String = Record.function, attaching handles: [(WritableKeyPath<Record, TextureTableHandle>, (any MTLTexture)?)] = [])
    { self.init(calling: function, ImageRecord(record, attaching: handles), alpha: (Record.alpha, Record.alpha)) }

    private init(calling function: String, _ record: ImageRecord = ImageRecord(), alpha: (input: ImageColorProgram.Alpha, output: ImageColorProgram.Alpha) = (.straight, .straight)) {
        self.init(stages: [Stage(function: function, record: record, alpha: alpha)])
    }

    // --- [TONE]

    public static func aces(_ tables: ImageAcesTables, inverse: Bool = false) -> Self {
        let record = ACESParameters(tables: .init(), rendering: tables.rendering, inverted: inverse ? 1 : 0)
        return Self(calling: inverse ? "aces_inverse" : "aces_forward", ImageRecord(record, attaching: [(\.tables, tables.texture)]))
    }

    public static func film(_ stock: FilmStock) -> Self { Self(stock.parameters) }

    public static func hlg(_ record: HLGTransferParameters, black: Float) -> Self {
        let transfer = Self(record)
        let peak = Double(record.range.peak)
        let relative = peak / 1000
        let gamma = (0.4...2).contains(relative) ? 1.2.addingProduct(0.42, log10(relative)) : 1.2 * pow(1.111, log2(relative))
        let lift = (3 * pow(Double(max(black, 0)) / peak, 1 / gamma)).squareRoot()
        let span = 1 - lift
        let decode = record.transfer.inverted != 0
        let (gain, offset) = decode ? (span, lift) : (1 / span, -lift / span)
        let adjust = Self(ColorRangeParameters(gain: Float(gain), offset: Float(offset), low: -.infinity, high: .infinity))
        let lifted = Self(stages: decode ? adjust.stages + transfer.stages : transfer.stages + adjust.stages)
        return black > 0 ? lifted : transfer
    }

    public static func photoreceptor(_ record: PhotoreceptorParameters, logMean: any MTLTexture, logMaximum: any MTLTexture, logMinimum: any MTLTexture, meanColor: any MTLTexture) -> Self {
        Self(calling: "photoreceptor", ImageRecord(record, attaching: [(\.logMean, logMean), (\.logMaximum, logMaximum), (\.logMinimum, logMinimum), (\.meanColor, meanColor)]))
    }

    // --- [CURVES]

    public static func cube(_ lut: ImageCubeLUT) -> Self { Self(calling: lut.lattice.textureType == .type3D ? "cube3d" : "cube", ImageRecord(lut.settings, attaching: [(\.lattice, lut.lattice)])) }

    public static func channelCurve(_ record: ChannelCurveParameters, table: ImageColorTable) throws(RenderingError) -> Self {
        let length = Int(record.length)
        let valid =
            switch record.flags {
            case .halfDomain: table.count == Int(UInt16.max) + 1
            case .inverted:
                length >= 2 && length == table.count
                    && [record.red, record.green, record.blue].allSatisfy { (span: MonotonicSpan) in
                        let start = Int(span.start)
                        let end = Int(span.end)
                        return start >= 0 && end > start && end < length
                    }
            case []: length >= 2 && length == table.count
            default: false
            }
        try RenderingError.require(valid, .parameters)
        return Self(calling: "channel_curve", ImageRecord(record, attaching: [(\.table, table.texture)]))
    }

    public static func tone(_ record: ToneGradingParameters, zones: any MTLTexture) -> Self { Self(calling: "tone", ImageRecord(record, attaching: [(\.zones, zones)])) }

    public static func rgbCurve(_ record: RGBCurveParameters, curves: any MTLTexture) -> Self { Self(calling: "rgb_curve", ImageRecord(record, attaching: [(\.curves, curves)])) }

    public static func hueCurve(_ record: HueCurveParameters, curves: any MTLTexture) -> Self { Self(calling: "hue_curve", ImageRecord(record, attaching: [(\.curves, curves)])) }

    public static func ramp(_ record: ColorRampParameters, colors: any MTLTexture, opacity: (any MTLTexture)? = nil) -> Self {
        Self(calling: "ramp", ImageRecord(record, attaching: [(\.colors, colors), (\.opacity, opacity)]))
    }

    public static func matte(_ table: ImageColorTable) -> Self { Self(calling: "matte", ImageRecord(MatteParameters(), attaching: [(\.table, table.texture)])) }

    // --- [DITHER]

    public static func orderedDither(_ record: UniformQuantizationParameters, thresholds: any MTLTexture) -> Self {
        Self(record, function: "uniform_ordered", attaching: [(\.dither.thresholds, thresholds)])
    }

    public static func whiteNoiseDither(_ record: UniformQuantizationParameters) -> Self { Self(record, function: "uniform_white_noise") }

    public static func blueNoiseDither(_ record: UniformQuantizationParameters, thresholds: any MTLTexture) -> Self {
        Self(record, function: "uniform_blue_noise", attaching: [(\.dither.thresholds, thresholds)])
    }

    public static func posterize(_ record: PosterizationParameters, thresholds: any MTLTexture) -> Self { Self(calling: "posterized", ImageRecord(record, attaching: [(\.thresholds, thresholds)])) }

    // --- [SIGNAL]

    public static func snow(_ record: VideoSnowParameters, densityCoverage: (any MTLTexture)? = nil) throws(RenderingError) -> Self {
        try RenderingError.require(record.density.value.isFinite && record.density.least.isFinite, .parameters)
        return Self(calling: "snow", ImageRecord(record, attaching: [(\.density.coverage, densityCoverage)]), alpha: (.premultiplied, .premultiplied))
    }

    public static func crossColor(_ record: CrossColorParameters, lowpass: any MTLTexture) -> Self { Self(calling: "cross_color", ImageRecord(record, attaching: [(\.lowpass, lowpass)])) }

    public static func bokehDepth(_ record: BokehDepthParameters, scaleCoverage: (any MTLTexture)? = nil) throws(RenderingError) -> Self {
        try RenderingError.require(record.radiusScale.value.isFinite && record.radiusScale.least.isFinite, .parameters)
        return Self(calling: "bokeh_depth", ImageRecord(record, attaching: [(\.radiusScale.coverage, scaleCoverage)]))
    }

    public static func pullIllumination(_ record: PullIlluminationParameters, color: any MTLTexture) -> Self {
        Self(calling: "pull_illumination", ImageRecord(record, attaching: [(\.color, color)]), alpha: (.premultiplied, .premultiplied))
    }

    public static func pullCoverage(_ record: PullCoverageParameters, by shape: ImageDistanceProgram, color: any MTLTexture) -> Self {
        var program = record
        program.program = shape.layout
        return Self(calling: "pull_coverage", ImageRecord(program, attaching: [(\.color, color)], followedBy: shape.steps), alpha: (.premultiplied, .premultiplied))
    }

    // --- [OVERLAYS]

    public static func difference(_ record: DifferenceParameters, reference: any MTLTexture, reach: (any MTLTexture)? = nil) throws(RenderingError) -> Self {
        try RenderingError.require(
            record.gain.isFinite && record.midpoint.isFinite && record.alphaBase.isFinite && record.alphaLimit.isFinite && record.alphaSlope.isFinite
                && (record.scaled == 0 || (reach.map { $0.width >= 2 } ?? false && record.low.isFinite && record.high.isFinite && record.low <= record.high)), .parameters)
        return Self(calling: "difference", ImageRecord(record, attaching: [(\.reference, reference), (\.reach, reach)]), alpha: (.premultiplied, .premultiplied))
    }

    public static func contours(_ record: ContoursParameters, light: any MTLTexture, above: ImageColorTable, below: ImageColorTable, burn: ImageColorTable) throws(RenderingError) -> Self {
        try RenderingError.require(
            record.step.isFinite && record.step >= 0 && !record.burnStops.isNaN && record.saturation.isFinite && record.dim.isFinite && record.lineWidth.isFinite && record.lineWidth >= 0
                && record.zeroWidth.isFinite && record.zeroWidth >= 0 && (0...1).contains(record.lineOpacity.x) && (0...1).contains(record.lineOpacity.y)
                && hatches(record.hatchGeometry, pitch: record.hatchPitch) && (0...1).contains(record.burnOpacity) && record.referenceLight.isFinite && record.referenceLight > 0, .parameters)
        let tables: [(WritableKeyPath<ContoursParameters, TextureTableHandle>, (any MTLTexture)?)] = [(\.light, light), (\.above, above.texture), (\.below, below.texture), (\.burn, burn.texture)]
        return Self(calling: "contours", ImageRecord(record, attaching: tables), alpha: (.premultiplied, .premultiplied))
    }

    public static func isolation(_ record: IsolationParameters, mask: any MTLTexture, outline: ImageColorTable, hatch: ImageColorTable? = nil) throws(RenderingError) -> Self {
        try RenderingError.require(
            record.saturation.isFinite && record.dim.isFinite && record.lineWidth.isFinite && record.lineWidth >= 0 && (0...1).contains(record.outlineOpacity)
                && hatches(record.hatchGeometry, pitch: record.hatchPitch) && (0...1).contains(record.hatchOpacity) && (record.hatchOpacity == 0 || hatch != nil) && record.boundary.isFinite,
            .parameters)
        let tables: [(WritableKeyPath<IsolationParameters, TextureTableHandle>, (any MTLTexture)?)] = [(\.mask, mask), (\.outline, outline.texture), (\.hatch, hatch?.texture)]
        return Self(calling: "isolation", ImageRecord(record, attaching: tables), alpha: (.premultiplied, .premultiplied))
    }

    private static func hatches(_ geometry: HatchGeometry, pitch: Float) -> Bool {
        pitch.isFinite && pitch >= 0 && geometry.turn.isFinite && geometry.phase.isFinite && (0...1).contains(geometry.duty) && geometry.filterWidth >= 0
    }
}

// --- [RECORDS] -------------------------------------------------------------------------

extension AffineColorParameters: ColorRecord { public static let function = "affine" }

extension ColorRangeParameters: ColorRecord { public static let function = "range" }

extension CDLParameters: ColorRecord { public static let function = "cdl" }

extension LogParameters: ColorRecord { public static let function = "log" }

extension ExponentParameters: ColorRecord { public static let function = "exponent" }

extension GammaTransferParameters: ColorRecord { public static let function = "transfer_gamma" }

extension PQTransferParameters: ColorRecord { public static let function = "transfer_pq" }

extension HLGTransferParameters: ColorRecord { public static let function = "transfer_hlg" }

extension TransferParameters: ColorRecord { public static let function = "transfer_aces_cc" }

extension LogTransferParameters: ColorRecord { public static let function = "transfer_log" }

extension GamutCompressionParameters: ColorRecord { public static let function = "gamut_compression" }

extension ChannelsParameters: ColorRecord { public static let function = "channels" }

extension PrimaryColorParameters: ColorRecord { public static let function = "primary" }

extension HueRangeParameters: ColorRecord { public static let function = "hue_range" }

extension HueWeightParameters: ColorRecord { public static let function = "hue_weight" }

extension ColorWheelParameters: ColorRecord { public static let function = "wheels" }

extension SigmoidToneCurveParameters: ColorRecord { public static let function = "tone_curve_sigmoid" }

extension SegmentedToneCurveParameters: ColorRecord { public static let function = "tone_curve_segmented" }

extension DragoToneCurveParameters: ColorRecord { public static let function = "tone_curve_drago" }

extension ToneCurveParameters: ColorRecord { public static let function = "tone_curve_reinhard" }

extension ExtendedReinhardToneCurveParameters: ColorRecord { public static let function = "tone_curve_reinhard_extended" }

extension HableToneCurveParameters: ColorRecord { public static let function = "tone_curve_hable" }

extension EETFParameters: ColorRecord { public static let function = "eetf" }

extension FilmParameters: ColorRecord { public static let function = "film" }

extension UniformQuantizationParameters: ColorRecord { public static let function = "uniform_rounding" }

extension FlickerGain: ColorRecord { public static let function = "flicker_gain" }

extension VideoNoiseParameters: ColorRecord { public static let function = "video_noise" }

extension VideoRasterParameters: ColorRecord { public static let function = "raster" }

extension EdgeLumaParameters: ColorRecord { public static let function = "edge_source_luma" }

extension WorldPositionParameters: ColorRecord { public static let function = "world_position" }

extension BrightPassParameters: ColorRecord {
    public static let function = "bright_pass"
    public static let alpha = ImageColorProgram.Alpha.premultiplied
}

extension PhotonNoiseParameters: ColorRecord {
    public static let function = "photon_noise"
    public static let alpha = ImageColorProgram.Alpha.premultiplied
}

extension GrainParameters: ColorRecord {
    public static let function = "grain"
    public static let alpha = ImageColorProgram.Alpha.premultiplied
}

extension FilmDamageMarks: ColorRecord {
    public static let function = "damage_marks"
    public static let alpha = ImageColorProgram.Alpha.premultiplied
}
