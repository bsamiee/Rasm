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
        let handle = lattice.gpuResourceID._impl
        let isVolume = lattice.textureType == .type3D
        self.lattice = lattice
        settings = .init(
            interpolation: interpolation, size: UInt32(size), domainMinimum: .init(x: minimum.x, y: minimum.y, z: minimum.z), domainMaximum: .init(x: maximum.x, y: maximum.y, z: maximum.z),
            lattice: .init(handle: isVolume ? 0 : handle), volume: .init(handle: isVolume ? handle : 0), keptTone: 0, keptColor: 0, extended: 0, reserved: 0)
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
    public static let negativeDesaturation = Self(calling: "negative_desaturation")
    public static let pbrNeutral = pbrNeutral(.standard)
    public static let acesFitted = acesFitted(.standard)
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
        return Self(calling: "aces", ImageRecord(record, attaching: [(\.tables, tables.texture)]))
    }

    public static func acesFitted(_ curve: ToneCurveParameters) -> Self { Self(curve, function: "aces_fitted") }

    public static func pbrNeutral(_ curve: ToneCurveParameters) -> Self { Self(curve, function: "pbr_neutral") }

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

    public static func cube(_ lut: ImageCubeLUT, keepingTone tone: Float = 0, color: Float = 0, extended: Bool = false) throws(RenderingError) -> Self {
        try RenderingError.require(0...1 ~= tone && 0...1 ~= color, .parameters)
        var record = lut.settings
        (record.keptTone, record.keptColor, record.extended) = (tone, color, extended ? 1 : 0)
        return Self(calling: "cube", ImageRecord(record, reading: [lut.lattice]))
    }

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

    public static func tone(_ record: ToneGradingParameters, zones: any MTLTexture) throws(RenderingError) -> Self {
        try RenderingError.require(record.zoneCount <= GradingLimit.zones.rawValue, .capacity(Int(record.zoneCount), limit: Int(GradingLimit.zones.rawValue)))
        return Self(calling: "tone", ImageRecord(record, attaching: [(\.zones, zones)]))
    }

    public static func rgbCurve(_ record: RGBCurveParameters, curves: any MTLTexture) -> Self { Self(calling: "rgb_curve", ImageRecord(record, attaching: [(\.curves, curves)])) }

    public static func hueCurve(_ record: HueCurveParameters, curves: any MTLTexture) -> Self { Self(calling: "hue_curve", ImageRecord(record, attaching: [(\.curves, curves)])) }

    public static func ramp(_ record: ColorRampParameters, colors: any MTLTexture, opacity: (any MTLTexture)? = nil) -> Self {
        Self(calling: "ramp", ImageRecord(record, attaching: [(\.colors, colors), (\.opacity, opacity)]))
    }

    public static func selectiveColor(_ record: SelectiveColorParameters, families: (any MTLTexture)? = nil) throws(RenderingError) -> Self {
        try RenderingError.require(record.count == 0 || families.map { $0.width >= Int(record.count) && $0.height >= 2 } ?? false, .parameters)
        return Self(calling: "selective_color", ImageRecord(record, attaching: [(\.families, families)]))
    }

    public static func matte(_ table: ImageColorTable) -> Self { Self(calling: "matte", ImageRecord(MatteParameters(), attaching: [(\.table, table.texture)])) }

    // --- [QUANTIZATION]

    public static func quantized(_ record: QuantizationParameters, thresholds: (any MTLTexture)? = nil) throws(RenderingError) -> Self {
        let stored: [ThresholdSource] = record.amount == 0 ? [] : [.screen, .masks]
        let shares: [Float] = [record.evenness, record.keptHue]
        try RenderingError.require((1...65_535).contains(record.maxCode) && record.amount.isFinite && record.amount >= 0, .parameters)
        try RenderingError.require(shares.allSatisfy { (0...1).contains($0) } && (record.dither.cell == 0 || (1...256).contains(record.dither.cell)), .parameters)
        try RenderingError.require(thresholds != nil || !stored.contains(record.dither.source), .parameters)
        return Self(record, attaching: [(\.dither.thresholds, thresholds)])
    }

    public static func halftone(_ print: ImagePrint, corner: SIMD2<Float>? = nil) -> Self {
        Self(calling: "halftone", ImageRecord(print.record(at: corner), reading: print.reads))
    }

    // --- [MEDIA]

    public static func film(table: any MTLTexture) throws(RenderingError) -> Self {
        try FilmStock.requireTable(table)
        return Self(FilmParameters(), attaching: [(\.table, table)])
    }

    public static func grain(_ record: PictureGrain, scan: (any MTLTexture)? = nil) throws(RenderingError) -> Self {
        try RenderingError.require(record.stock != .measured, .parameters)
        return Self(record, attaching: [(\.scan, scan)])
    }

    public static func damage(_ record: PictureDamage, marks: [FilmMarks]) throws(RenderingError) -> Self {
        try record.damage.requireDrawable(marks)
        var counted = record
        counted.damage.populations = UInt32(marks.count)
        return Self(
            calling: "picture_damage", ImageRecord(counted, followedBy: [ImageRecord(packing: marks)]), alpha: (.premultiplied, .premultiplied))
    }

    public static func burn(_ record: FilmBurn) -> Self { Self(record) }

    public static func flicker(stops: any MTLTexture) throws(RenderingError) -> Self {
        try RenderingError.require(stops.pixelFormat == .r32Float, .pixelFormat(stops.pixelFormat))
        try RenderingError.require(stops.width == 1 && stops.height == 1, .matchingExtent)
        return Self(FlickerGain(), attaching: [(\.stops, stops)])
    }

    // --- [LIGHT]

    public static func defocusRadius(_ record: DefocusRadius, scaleCoverage: (any MTLTexture)? = nil) throws(RenderingError) -> Self {
        try RenderingError.require(record.scale.value.isFinite && record.scale.least.isFinite && record.limit.isFinite && record.limit >= 0, .parameters)
        return Self(record, attaching: [(\.scale.coverage, scaleCoverage)])
    }

    public static func lensVignette(_ record: LensVignette, color: any MTLTexture) -> Self { Self(record, attaching: [(\.color, color)]) }

    public static func shapeVignette(_ record: ShapeVignette, by shape: ImageDistanceProgram, color: any MTLTexture) -> Self {
        var program = record
        program.program = shape.layout
        return Self(calling: "shape_vignette", ImageRecord(program, attaching: [(\.color, color)], followedBy: shape.steps), alpha: (.premultiplied, .premultiplied))
    }

    public static func cloud(_ record: CloudLayer, colors: any MTLTexture, glow: (any MTLTexture)? = nil, cover: (any MTLTexture)? = nil) -> Self {
        Self(record, attaching: [(\.colors, colors), (\.glow, glow), (\.cover.coverage, cover)])
    }

    // --- [OVERLAYS]

    public static func difference(_ record: DifferenceParameters, reference: any MTLTexture, reach: (any MTLTexture)? = nil) throws(RenderingError) -> Self {
        try RenderingError.require(
            record.gain.isFinite && record.midpoint.isFinite && record.alphaBase.isFinite && record.alphaLimit.isFinite && record.alphaSlope.isFinite
                && (record.scaled == 0 || (reach.map { $0.width >= 2 } ?? false && record.low.isFinite && record.high.isFinite && record.low <= record.high)), .parameters)
        return Self(calling: "difference", ImageRecord(record, attaching: [(\.reference, reference), (\.reach, reach)]), alpha: (.premultiplied, .premultiplied))
    }

    public static func overlay(
        _ record: OverlayParameters, field: any MTLTexture, above: ImageColorTable? = nil, below: ImageColorTable? = nil, hatch: ImageColorTable? = nil
    ) throws(RenderingError) -> Self {
        let shares = [record.aboveOpacity, record.belowOpacity, record.hatchOpacity, record.hatchDuty]
        let measures = [record.reference, record.spacing, record.originWidth, record.lineWidth, record.hatchFilter]
        try RenderingError.require(
            shares.allSatisfy { (0...1).contains($0) } && measures.allSatisfy { $0.isFinite && $0 >= 0 } && record.saturation.isFinite && record.dim.isFinite && !record.origin.isNaN
                && !record.keptFrom.isNaN && !record.hatchedFrom.isNaN && record.hatchPhase.isFinite && record.hatchWave.x.isFinite && record.hatchWave.y.isFinite
                && (record.aboveOpacity == 0 || above != nil) && (record.belowOpacity == 0 || below != nil) && (record.hatchOpacity == 0 || hatch != nil), .parameters)
        return Self(record, attaching: [(\.field, field), (\.above, above?.texture), (\.below, below?.texture), (\.hatch, hatch?.texture)])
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

extension PeakToneCurveParameters: ColorRecord { public static let function = "tone_curve_peak" }

extension NightSightParameters: ColorRecord { public static let function = "night_sight" }

extension QuantizationParameters: ColorRecord { public static let function = "quantized" }

extension EdgeLumaParameters: ColorRecord { public static let function = "edge_source_luma" }

extension WorldPositionParameters: ColorRecord { public static let function = "world_position" }

extension DefocusRadius: ColorRecord { public static let function = "defocus_radius" }

extension FlickerGain: ColorRecord { public static let function = "flicker_gain" }

extension FilmParameters: ColorRecord { public static let function = "film" }

// --- [PREMULTIPLIED]

extension ChromaKeyParameters: ColorRecord {
    public static let function = "chroma_key"
    public static let alpha = ImageColorProgram.Alpha.premultiplied
}

extension ThresholdMatteParameters: ColorRecord {
    public static let function = "threshold_matte"
    public static let alpha = ImageColorProgram.Alpha.premultiplied
}

extension ColorFillParameters: ColorRecord {
    public static let function = "color_fill"
    public static let alpha = ImageColorProgram.Alpha.premultiplied
}

extension OverlayParameters: ColorRecord {
    public static let function = "overlay"
    public static let alpha = ImageColorProgram.Alpha.premultiplied
}

extension CloudLayer: ColorRecord {
    public static let function = "cloud"
    public static let alpha = ImageColorProgram.Alpha.premultiplied
}

extension LensVignette: ColorRecord {
    public static let function = "lens_vignette"
    public static let alpha = ImageColorProgram.Alpha.premultiplied
}

extension BrightPassParameters: ColorRecord {
    public static let function = "bright_pass"
    public static let alpha = ImageColorProgram.Alpha.premultiplied
}

extension PhotonNoiseParameters: ColorRecord {
    public static let function = "photon_noise"
    public static let alpha = ImageColorProgram.Alpha.premultiplied
}

extension PictureGrain: ColorRecord {
    public static let function = "picture_grain"
    public static let alpha = ImageColorProgram.Alpha.premultiplied
}

extension FilmBurn: ColorRecord {
    public static let function = "picture_burn"
    public static let alpha = ImageColorProgram.Alpha.premultiplied
}
