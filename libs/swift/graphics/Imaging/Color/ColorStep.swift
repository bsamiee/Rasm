internal import Darwin
public import Foundation
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct ColorCube: Equatable, Sendable {
    public let size: Int
    public let minimum: SIMD3<Float>
    public let maximum: SIMD3<Float>
    public let interpolation: Lut_interpolation_code
    fileprivate let samples: [SIMD4<Float>]
    package let bytes: Data

    public init(
        size: Int, samples: [SIMD3<Float>], minimum: SIMD3<Float> = .zero, maximum: SIMD3<Float> = .one, interpolation: Lut_interpolation_code = .lut_interpolation_code_tetrahedral
    ) throws(RenderingError) {
        try Self.validate(size: size, count: samples.count, minimum: minimum, maximum: maximum)
        try RenderingError.require(samples.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }, .parameters)
        self.size = size
        self.minimum = minimum
        self.maximum = maximum
        self.interpolation = interpolation
        let rgba = samples.map { SIMD4($0, 1) }
        self.samples = rgba
        bytes = rgba.withUnsafeBufferPointer { buffer in unsafe Data(buffer: buffer) }
    }

    public init(contentsOf url: URL, interpolation: Lut_interpolation_code = .lut_interpolation_code_tetrahedral) throws(RenderingError) {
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
    let settings: Cube_parameters
    let lattice: any MTLTexture

    public init(_ cube: ColorCube, on device: any MTLDevice) throws(RenderingError) {
        try self.init(size: cube.size, lattice: ImageColorTable(cube.samples, on: device), minimum: cube.minimum, maximum: cube.maximum, interpolation: cube.interpolation)
    }

    public init(
        size: Int, lattice: ImageColorTable, minimum: SIMD3<Float> = .zero, maximum: SIMD3<Float> = .one, interpolation: Lut_interpolation_code = .lut_interpolation_code_tetrahedral
    ) throws(RenderingError) { try self.init(size: size, count: lattice.count, lattice: lattice.texture, minimum: minimum, maximum: maximum, interpolation: interpolation) }

    public init(
        _ volume: any MTLTexture, minimum: SIMD3<Float> = .zero, maximum: SIMD3<Float> = .one, interpolation: Lut_interpolation_code = .lut_interpolation_code_tetrahedral
    ) throws(RenderingError) {
        try RenderingError.require(volume.textureType == .type3D, .textureType(.type3D))
        try RenderingError.require(volume.height == volume.width && volume.depth == volume.width, .matchingExtent)
        try RenderingError.require(volume.usage.isEmpty || volume.usage.contains(.shaderRead), .textureUsage(.shaderRead))
        try self.init(size: volume.width, count: volume.width * volume.height * volume.depth, lattice: volume, minimum: minimum, maximum: maximum, interpolation: interpolation)
    }

    private init(size: Int, count: Int, lattice: any MTLTexture, minimum: SIMD3<Float>, maximum: SIMD3<Float>, interpolation: Lut_interpolation_code) throws(RenderingError) {
        try ColorCube.validate(size: size, count: count, minimum: minimum, maximum: maximum)
        let handle = lattice.gpuResourceID._impl
        let isVolume = lattice.textureType == .type3D
        self.lattice = lattice
        settings = .init(
            interpolation: interpolation, size: UInt32(size), domain_minimum: .init(x: minimum.x, y: minimum.y, z: minimum.z), domain_maximum: .init(x: maximum.x, y: maximum.y, z: maximum.z),
            lattice: .init(handle: isVolume ? 0 : handle), volume: .init(handle: isVolume ? handle : 0), kept_tone: 0, kept_color: 0, extended: 0, reserved: 0)
    }
}

public struct ImageAcesTables: Sendable {
    public let texture: any MTLTexture
    public let passes: [Pass]
    let rendering: Aces_rendering

    public init(_ rendering: Aces_rendering, on device: any MTLDevice) throws(RenderingError) {
        try RenderingError.require((1...12).contains(rendering.nominal_length), .parameters)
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

    public init<Record: ColorRecord & BitwiseCopyable>(
        _ record: Record, function: String = Record.function, attaching handles: [(WritableKeyPath<Record, metal_table_texture>, (any MTLTexture)?)] = []
    ) { self.init(calling: function, ImageRecord(record, attaching: handles), alpha: (Record.alpha, Record.alpha)) }

    private init(calling function: String, _ record: ImageRecord = ImageRecord(), alpha: (input: ImageColorProgram.Alpha, output: ImageColorProgram.Alpha) = (.straight, .straight)) {
        self.init(stages: [Stage(function: function, record: record, alpha: alpha)])
    }

    // --- [TONE]

    public static func aces(_ tables: ImageAcesTables, inverse: Bool = false) -> Self {
        let record = Aces_parameters(tables: .init(), rendering: tables.rendering, inverted: inverse ? 1 : 0)
        return Self(calling: "aces", ImageRecord(record, attaching: [(\.tables, tables.texture)]))
    }

    public static func acesFitted(_ curve: Tone_curve_parameters) -> Self { Self(curve, function: "aces_fitted") }

    public static func pbrNeutral(_ curve: Tone_curve_parameters) -> Self { Self(curve, function: "pbr_neutral") }

    public static func hlg(_ record: Transfer_hlg_parameters, black: Float) -> Self {
        var adjusted = record
        adjusted.black = black
        return Self(adjusted)
    }

    public static func photoreceptor(_ record: Photoreceptor_parameters, logMean: any MTLTexture, logMaximum: any MTLTexture, logMinimum: any MTLTexture, meanColor: any MTLTexture) -> Self {
        Self(calling: "photoreceptor", ImageRecord(record, attaching: [(\.log_mean, logMean), (\.log_maximum, logMaximum), (\.log_minimum, logMinimum), (\.mean_color, meanColor)]))
    }

    // --- [CURVES]

    public static func cube(_ lut: ImageCubeLUT, keepingTone tone: Float = 0, color: Float = 0, extended: Bool = false) throws(RenderingError) -> Self {
        try RenderingError.require(0...1 ~= tone && 0...1 ~= color, .parameters)
        var record = lut.settings
        (record.kept_tone, record.kept_color, record.extended) = (tone, color, extended ? 1 : 0)
        return Self(calling: "cube", ImageRecord(record, reading: [lut.lattice]))
    }

    public static func channelCurve(_ record: Channel_curve_parameters, table: ImageColorTable) throws(RenderingError) -> Self {
        let length = Int(record.length)
        let valid =
            switch record.flags {
            case .channel_curve_flag_half_domain: table.count == Int(UInt16.max) + 1
            case .channel_curve_flag_inverted:
                length >= 2 && length == table.count
                    && [record.red, record.green, record.blue].allSatisfy { (span: Monotonic_span_parameters) in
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

    public static func tone(_ record: Tone_parameters, zones: any MTLTexture) throws(RenderingError) -> Self {
        try RenderingError.require(record.zone_count <= Grading_limit.grading_limit_zones.rawValue, .capacity(Int(record.zone_count), limit: Int(Grading_limit.grading_limit_zones.rawValue)))
        return Self(calling: "tone", ImageRecord(record, attaching: [(\.zones, zones)]))
    }

    public static func rgbCurve(_ record: Rgb_curve_parameters, curves: any MTLTexture) -> Self { Self(calling: "rgb_curve", ImageRecord(record, attaching: [(\.curves, curves)])) }

    public static func hueCurve(_ record: Hue_curve_parameters, curves: any MTLTexture) -> Self { Self(calling: "hue_curve", ImageRecord(record, attaching: [(\.curves, curves)])) }

    public static func ramp(_ record: Ramp_parameters, colors: any MTLTexture, opacity: (any MTLTexture)? = nil) -> Self {
        Self(calling: "ramp", ImageRecord(record, attaching: [(\.colors, colors), (\.opacity, opacity)]))
    }

    public static func selectiveColor(_ record: Selective_color_parameters, families: (any MTLTexture)? = nil) throws(RenderingError) -> Self {
        try RenderingError.require(record.count < 1 || families.map { $0.width >= Int(record.count) && $0.height >= 2 } ?? false, .parameters)
        return Self(calling: "selective_color", ImageRecord(record, attaching: [(\.families, families)]))
    }

    public static func matte(_ table: ImageColorTable) -> Self { Self(calling: "matte", ImageRecord(Matte_parameters(), attaching: [(\.table, table.texture)])) }

    // --- [QUANTIZATION]

    public static func quantized(_ record: Quantized, thresholds: (any MTLTexture)? = nil) throws(RenderingError) -> Self {
        let stored: [Threshold_code] = record.amount == 0 ? [] : [.threshold_code_screen, .threshold_code_masks]
        let shares: [Float] = [record.evenness, record.kept_hue]
        try RenderingError.require((1...65_535).contains(record.max_code) && record.amount.isFinite && record.amount >= 0, .parameters)
        try RenderingError.require(shares.allSatisfy { (0...1).contains($0) } && (record.dither.cell == 0 || (1...256).contains(record.dither.cell)), .parameters)
        try RenderingError.require(thresholds != nil || !stored.contains(record.dither.source), .parameters)
        return Self(record, attaching: [(\.dither.thresholds, thresholds)])
    }

    public static func halftone(_ print: ImagePrint, corner: SIMD2<Float>? = nil) -> Self { Self(calling: "halftone", ImageRecord(print.record(at: corner), reading: print.reads)) }

    // --- [MEDIA]

    public static func film(table: any MTLTexture) throws(RenderingError) -> Self {
        try FilmStock.requireTable(table)
        return Self(Film_parameters(), attaching: [(\.table, table)])
    }

    public static func grain(_ record: Picture_grain, scan: (any MTLTexture)? = nil) throws(RenderingError) -> Self {
        try RenderingError.require(record.stock != .measured, .parameters)
        return Self(record, attaching: [(\.scan, scan)])
    }

    public static func damage(_ record: Picture_damage, marks: [Film_marks]) throws(RenderingError) -> Self {
        try record.damage.requireDrawable(marks)
        var counted = record
        counted.damage.populations = UInt32(marks.count)
        return Self(calling: "picture_damage", ImageRecord(counted, followedBy: [ImageRecord(packing: marks)]), alpha: (.premultiplied, .premultiplied))
    }

    public static func flicker(stops: any MTLTexture) throws(RenderingError) -> Self {
        try RenderingError.require(stops.pixelFormat == .r32Float, .pixelFormat(stops.pixelFormat))
        try RenderingError.require(stops.width == 1 && stops.height == 1, .matchingExtent)
        return Self(Flicker_gain(), attaching: [(\.stops, stops)])
    }

    // --- [LIGHT]

    public static func defocusRadius(_ record: Defocus_radius, scaleCoverage: (any MTLTexture)? = nil) throws(RenderingError) -> Self {
        try RenderingError.require(record.scale.value.isFinite && record.scale.least.isFinite && record.limit.isFinite && record.limit >= 0, .parameters)
        return Self(record, attaching: [(\.scale.coverage, scaleCoverage)])
    }

    public static func lensVignette(_ record: Lens_vignette, color: any MTLTexture) -> Self { Self(record, attaching: [(\.color, color)]) }

    public static func shapeVignette(_ record: Shape_vignette, by shape: ImageDistanceProgram, color: any MTLTexture) -> Self {
        var program = record
        program.program = shape.layout
        return Self(calling: "shape_vignette", ImageRecord(program, attaching: [(\.color, color)], followedBy: shape.steps), alpha: (.premultiplied, .premultiplied))
    }

    public static func cloud(_ record: Cloud_picture, colors: any MTLTexture, glow: (any MTLTexture)? = nil, cover: (any MTLTexture)? = nil) -> Self {
        Self(record, attaching: [(\.colors, colors), (\.glow, glow), (\.cover.coverage, cover)])
    }

    // --- [OVERLAYS]

    public static func difference(_ record: Difference_parameters, reference: any MTLTexture, reach: (any MTLTexture)? = nil) throws(RenderingError) -> Self {
        try RenderingError.require(
            record.gain.isFinite && record.midpoint.isFinite && record.alpha_base.isFinite && record.alpha_limit.isFinite && record.alpha_slope.isFinite
                && (record.scaled == 0 || (reach.map { $0.width >= 2 } ?? false && record.low.isFinite && record.high.isFinite && record.low <= record.high)), .parameters)
        return Self(calling: "difference", ImageRecord(record, attaching: [(\.reference, reference), (\.reach, reach)]), alpha: (.premultiplied, .premultiplied))
    }

    public static func overlay(_ record: Overlay, field: any MTLTexture, above: ImageColorTable? = nil, below: ImageColorTable? = nil, hatch: ImageColorTable? = nil) throws(RenderingError) -> Self {
        let shares = [record.above_opacity, record.below_opacity, record.hatch_opacity, record.hatch_duty]
        let measures = [record.reference, record.spacing, record.origin_width, record.line_width, record.hatch_filter]
        try RenderingError.require(
            shares.allSatisfy { (0...1).contains($0) } && measures.allSatisfy { $0.isFinite && $0 >= 0 } && record.saturation.isFinite && record.dim.isFinite && !record.origin.isNaN
                && !record.kept_from.isNaN && !record.hatched_from.isNaN && record.hatch_phase.isFinite && record.hatch_wave.x.isFinite && record.hatch_wave.y.isFinite
                && (record.above_opacity == 0 || above != nil) && (record.below_opacity == 0 || below != nil) && (record.hatch_opacity == 0 || hatch != nil), .parameters)
        return Self(record, attaching: [(\.field, field), (\.above, above?.texture), (\.below, below?.texture), (\.hatch, hatch?.texture)])
    }
}

// --- [RECORDS] -------------------------------------------------------------------------

extension Affine_parameters: ColorRecord { public static let function = "affine" }

extension Range_parameters: ColorRecord { public static let function = "range" }

extension Cdl_parameters: ColorRecord { public static let function = "cdl" }

extension Log_parameters: ColorRecord { public static let function = "log" }

extension Exponent_parameters: ColorRecord { public static let function = "exponent" }

extension Transfer_gamma_parameters: ColorRecord { public static let function = "transfer_gamma" }

extension Transfer_pq_parameters: ColorRecord { public static let function = "transfer_pq" }

extension Transfer_hlg_parameters: ColorRecord { public static let function = "transfer_hlg" }

extension Transfer_parameters: ColorRecord { public static let function = "transfer_aces_cc" }

extension Transfer_log_parameters: ColorRecord { public static let function = "transfer_log" }

extension Gamut_compression_parameters: ColorRecord { public static let function = "gamut_compression" }

extension Channels_parameters: ColorRecord { public static let function = "channels" }

extension Primary_parameters: ColorRecord { public static let function = "primary" }

extension Hue_range_parameters: ColorRecord { public static let function = "hue_range" }

extension Hue_weight_parameters: ColorRecord { public static let function = "hue_weight" }

extension Wheels_parameters: ColorRecord { public static let function = "wheels" }

extension Tone_curve_sigmoid_parameters: ColorRecord { public static let function = "tone_curve_sigmoid" }

extension Tone_curve_segmented_parameters: ColorRecord { public static let function = "tone_curve_segmented" }

extension Tone_curve_drago_parameters: ColorRecord { public static let function = "tone_curve_drago" }

extension Tone_curve_parameters: ColorRecord { public static let function = "tone_curve_reinhard" }

extension Tone_curve_reinhard_extended_parameters: ColorRecord { public static let function = "tone_curve_reinhard_extended" }

extension Tone_curve_hable_parameters: ColorRecord { public static let function = "tone_curve_hable" }

extension Eetf_parameters: ColorRecord { public static let function = "eetf" }

extension Tone_curve_peak_parameters: ColorRecord { public static let function = "tone_curve_peak" }

extension Night_sight: ColorRecord { public static let function = "night_sight" }

extension Quantized: ColorRecord { public static let function = "quantized" }

extension Edge_source_luma_parameters: ColorRecord { public static let function = "edge_source_luma" }

extension World_position_parameters: ColorRecord { public static let function = "world_position" }

extension Defocus_radius: ColorRecord { public static let function = "defocus_radius" }

extension Flicker_gain: ColorRecord { public static let function = "flicker_gain" }

extension Film_parameters: ColorRecord { public static let function = "film" }

// --- [PREMULTIPLIED]

extension Chroma_key: ColorRecord {
    public static let function = "chroma_key"
    public static let alpha = ImageColorProgram.Alpha.premultiplied
}

extension Threshold_matte: ColorRecord {
    public static let function = "threshold_matte"
    public static let alpha = ImageColorProgram.Alpha.premultiplied
}

extension Color_fill: ColorRecord {
    public static let function = "color_fill"
    public static let alpha = ImageColorProgram.Alpha.premultiplied
}

extension Overlay: ColorRecord {
    public static let function = "overlay"
    public static let alpha = ImageColorProgram.Alpha.premultiplied
}

extension Cloud_picture: ColorRecord {
    public static let function = "cloud"
    public static let alpha = ImageColorProgram.Alpha.premultiplied
}

extension Lens_vignette: ColorRecord {
    public static let function = "lens_vignette"
    public static let alpha = ImageColorProgram.Alpha.premultiplied
}

extension Bright_pass_parameters: ColorRecord {
    public static let function = "bright_pass"
    public static let alpha = ImageColorProgram.Alpha.premultiplied
}

extension Photon_noise_parameters: ColorRecord {
    public static let function = "photon_noise"
    public static let alpha = ImageColorProgram.Alpha.premultiplied
}

extension Picture_grain: ColorRecord {
    public static let function = "picture_grain"
    public static let alpha = ImageColorProgram.Alpha.premultiplied
}
