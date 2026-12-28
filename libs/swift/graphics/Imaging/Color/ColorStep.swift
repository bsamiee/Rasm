internal import Algorithms
public import Color
public import Foundation
public import ImagingLayout
public import Rendering
public import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

// --- [TABLES]

public struct ColorTable: Equatable, Sendable {
    public static let empty = Self(width: 0, texels: [])

    internal let width: Int
    internal let texels: [SIMD4<Float>]

    public init(_ rows: [[SIMD4<Float>]]) {
        let width = rows.lazy.map(\.count).max() ?? 0
        self.init(width: width, texels: rows.flatMap { row in row + repeatElement(.zero, count: width - row.count) })
    }

    public init(_ stock: FilmStock) { self.init(width: FilmStock.extent.width, bytes: stock.texels) }

    public init?(_ picture: FieldPicture) {
        switch picture.numbers() {
        case (let bytes, let width, _)?: self.init(width: width, bytes: bytes)
        case nil: return nil
        }
    }

    fileprivate init(width: Int, texels: [SIMD4<Float>]) { (self.width, self.texels) = (width, texels) }

    private init(width: Int, bytes: Data) {
        let count = bytes.count / MemoryLayout<SIMD4<Float>>.stride
        self.init(
            width: width,
            texels: unsafe Array(unsafeUninitializedCapacity: count) { texels, held in
                held = unsafe bytes.copyBytes(to: UnsafeMutableRawBufferPointer(texels)) / MemoryLayout<SIMD4<Float>>.stride
            })
    }

    fileprivate init(knots curves: [[SIMD3<Float>]], periods: [Float?]) {
        self.init(
            zip(curves, periods).map { points, period in
                let knots = points.lazy.filter { point in (0..<3).allSatisfy { point[$0].isFinite } }.uniqued(on: \.x).sorted { left, right in left.x < right.x }
                return [SIMD4(Float(knots.count), period ?? 0, period == nil ? 0 : 1, 0)] + knots.map { SIMD4($0, 0) }
            })
    }

    package var bytes: Data {
        let stride = MemoryLayout<Step_table>.stride + texels.count * MemoryLayout<SIMD4<Float>>.stride
        return Data(of: [Step_table(stride: UInt32(stride), width: UInt32(width), height: UInt32(width == 0 ? 0 : texels.count / width), reserved: 0)]) + Data(of: texels)
    }
}

public struct ColorCube: Equatable, Sendable {
    public let size: Int
    public let minimum: SIMD3<Float>
    public let maximum: SIMD3<Float>
    public let interpolation: Lut_interpolation_code
    internal let table: ColorTable

    public init(
        size: Int, samples: [SIMD3<Float>], minimum: SIMD3<Float> = .zero, maximum: SIMD3<Float> = .one, interpolation: Lut_interpolation_code = .lut_interpolation_code_tetrahedral
    ) throws(RenderingError) {
        try RenderingError.require(
            size > 0 && samples.count / size / size == size && samples.count == size * size * size && samples.allSatisfy { sample in (0..<3).allSatisfy { sample[$0].isFinite } }
                && (0..<3).allSatisfy { minimum[$0].isFinite && maximum[$0].isFinite && minimum[$0] < maximum[$0] }, .parameters)
        (self.size, self.minimum, self.maximum, self.interpolation) = (size, minimum, maximum, interpolation)
        table = ColorTable(width: size * size, texels: samples.map { sample in SIMD4(sample, 1) })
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
        try self.init(size: Self.required(table.size, at: url), samples: table.samples, minimum: table.minimum, maximum: table.maximum, interpolation: interpolation)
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

// --- [STEPS]

public protocol ColorStepRecord: ColorRecord, BitwiseCopyable { static var code: imaging_color_step_code { get } }

extension ColorStepRecord {
    public static var function: String { code.function }
    public static var alpha: metal_pixel_alpha { imaging_color_step_alpha(code) }
}

public struct ColorStep: Equatable, Sendable {
    internal struct Table: Equatable, Sendable {
        let place: Int
        let table: ColorTable
    }

    internal let code: imaging_color_step_code
    internal let tables: [Table]
    private let record: AuthoredRecord
    private let rows: Data
    private let space: imaging_working_space
    private var share: Float = 1
    private var mask: Following? = nil

    private init(_ code: imaging_color_step_code, in space: imaging_working_space, record: AuthoredRecord, rows: Data = Data(), tables: [Table] = []) {
        (self.code, self.space, self.record, self.rows, self.tables) = (code, space, record, rows, tables)
    }

    public init<Record: ColorStepRecord>(
        _ record: Record, in space: imaging_working_space = .light, tables: [(member: KeyPath<Record, metal_table_texture>, table: ColorTable)] = [], _ members: [FieldMember<Record>] = []
    ) {
        self.init(
            Record.code, in: space, record: AuthoredRecord(record, members),
            tables: tables.compactMap { member, table in MemoryLayout<Record>.offset(of: member).map { place in Table(place: place, table: table) } })
    }

    public func share(_ share: Float) -> Self {
        var step = self
        step.share = min(max(share, 0), 1)
        return step
    }

    public func limited(to field: Field, at knots: [FieldResponse.Knot] = []) -> Self {
        var step = self
        step.mask = Following(field, at: knots)
        return step
    }

    package var authored: AuthoredRecord { laid(tables.reduce(rows) { bytes, held in bytes + held.table.bytes }) }

    internal func standalone() throws(RenderingError) -> AuthoredRecord {
        let alone = laid(rows)
        try RenderingError.require(alone.members.isEmpty && alone.controls.isEmpty, .parameters)
        return alone
    }

    private func laid(_ payload: Data) -> AuthoredRecord {
        let body = record.followed(by: payload)
        let stride = MemoryLayout<imaging_color_step>.stride + RecordArena.aligned(body.bytes.count)
        let kept = mask.map { mask in [FieldMember<imaging_color_step>.varying(\.kept, following: mask.scaled(from: 1, to: Double(1 - share)))] } ?? []
        return AuthoredRecord(imaging_color_step(stride: UInt32(stride), code: code, space: space, kept: 1 - share), kept).followed(by: body)
    }
}

public enum ToneCurve: Equatable, Sendable {
    case aces
    case neutral
    case reinhard(white: Float = .infinity)
    case filmic(
        white: Float = 11.2, shoulder: Float = 0.15, linear: Float = 0.5, angle: Float = 0.1, toe: Float = 0.2, numerator: Float = 0.02, denominator: Float = 0.3)
    case sigmoid(contrast: Float = 1.5, skew: Float = 0, black: Float = 0.000152)
    case segmented(toeStrength: Float = 0.5, toeLength: Float = 0.5, shoulderStops: Float = 2, shoulderLength: Float = 0.5, shoulderAngle: Float = 1, gamma: Float = 1)
    case logarithmic(white: Float = 11.2, bias: Float = 0.85)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LIGHT]

extension ColorStep {
    public static func exposure(stops: SIMD3<Float>, _ members: FieldMember<Imaging_exposure>...) -> Self { Self(Imaging_exposure(stops: .init(stops)), members) }

    public static func exposure(stops: Float, _ members: FieldMember<Imaging_exposure>...) -> Self { Self(Imaging_exposure(stops: .init(SIMD3(repeating: stops))), members) }

    public static func primary(
        lift: SIMD3<Float> = .zero, gamma: SIMD3<Float> = .one, gain: SIMD3<Float> = .one, saturation: Float = 1, vibrance: Float = 0, preserveHue: Float = 0,
        _ members: FieldMember<Primary_parameters>...
    ) -> Self {
        let power = simd_max(gamma, SIMD3(repeating: .leastNormalMagnitude))
        let record = Primary_parameters.neutral.with { record in
            (record.lift, record.power, record.saturation, record.vibrance, record.preserve_hue) = (.init(lift), .init(power), saturation, vibrance, preserveHue)
            record.scale = .init(simd_float3((0..<3).map { index in pow(max(gain[index], 0), 1 / power[index]) }))
        }
        return Self(record, members)
    }

    public static func cdl(
        slope: SIMD3<Float> = .one, offset: SIMD3<Float> = .zero, power: SIMD3<Float> = .one, saturation: Float = 1, in space: imaging_working_space = .logarithm,
        _ members: FieldMember<Cdl_parameters>...
    ) -> Self {
        let record = Cdl_parameters.neutral.with { record in (record.slope, record.offset, record.power, record.saturation) = (.init(slope), .init(offset), .init(power), saturation) }
        return Self(record, in: space, members)
    }

    public static func wheels(
        shadows: SIMD3<Float> = .one, midtones: SIMD3<Float> = .one, highlights: SIMD3<Float> = .one, global: SIMD3<Float> = .one, saturation: SIMD3<Float> = .one,
        crossing: (shadowsEnd: Float, highlightsStart: Float, highlightsEnd: Float) = (0.3, 0.55, 1), _ members: FieldMember<Wheels_parameters>...
    ) -> Self {
        let record = Wheels_parameters.neutral.with { record in
            (record.shadows, record.midtones, record.highlights, record.global, record.saturation) = (.init(shadows), .init(midtones), .init(highlights), .init(global), .init(saturation))
            (record.shadows_end, record.highlights_start, record.highlights_end) = crossing
        }
        return Self(record, members)
    }

    public static func zones(_ zones: imaging_tone_zones, style: Grading_style_parameters = .linear) -> Self {
        let width = Int(imaging_tone_table_width)
        var texels = [SIMD4<Float>](repeating: .zero, count: width * Int(imaging_tone_table_rows))
        let count = texels.withUnsafeMutableBufferPointer { texels in unsafe imaging_tone_zones_table(zones, style.style, texels.baseAddress.unsafelyUnwrapped) }
        return Self(Tone_parameters(zones: .init(), style: style, zone_count: count), tables: [(\.zones, ColorTable(width: width, texels: Array(texels.prefix(4 * width * Int(count)))))])
    }

    public static func vignette(
        _ strength: Float = 0.45, reach: Float = 2.2, color: PerceptualColor = .black, center: SIMD2<Float> = SIMD2(repeating: 0.5), roundness: Float = 1, highlights: Float = 0, barrel: Float = 0,
        _ members: FieldMember<Lens_vignette>...
    ) -> Self {
        var lens = Lens()
        (lens.projection.center, lens.projection.size, lens.pupil.barrel) = (SIMD2(0.5 - center.x, center.y - 0.5), SIMD2(1, max(roundness, .ulpOfOne)), barrel)
        let light = color.linearRGBA(.sRGB)
        let record = Lens_vignette(color: .init(), lens: lens, opacity: strength * light.w, strength: max(0, reach), highlights: highlights)
        return Self(record, tables: [(\.color, ColorTable([[SIMD4(SIMD3(light.x, light.y, light.z), 1)]]))], members)
    }
}

// --- [CURVES]

extension ColorStep {
    public static func curves(
        red: [SIMD3<Float>] = [], green: [SIMD3<Float>] = [], blue: [SIMD3<Float>] = [], master: [SIMD3<Float>] = [], preserveHue: Float = 0, style: Grading_style_parameters = .video,
        _ members: FieldMember<Rgb_curve_parameters>...
    ) -> Self {
        let table = ColorTable(knots: [red, green, blue, master], periods: Array(repeating: nil, count: 4))
        return Self(Rgb_curve_parameters(curves: .init(), style: style, preserve_hue: preserveHue), tables: [(\.curves, table)], members)
    }

    public static func hueCurves(_ curves: [Hue_curve_kind_code: [SIMD3<Float>]], style: Grading_style_parameters = .linear, _ members: FieldMember<Hue_curve_parameters>...) -> Self {
        let kinds: [(kind: Hue_curve_kind_code, period: Float?)] = [
            (.hue_curve_kind_code_hue_hue, 1), (.hue_curve_kind_code_hue_sat, 0), (.hue_curve_kind_code_hue_lum, 0), (.hue_curve_kind_code_lum_sat, nil), (.hue_curve_kind_code_sat_sat, nil),
            (.hue_curve_kind_code_lum_lum, nil), (.hue_curve_kind_code_sat_lum, nil), (.hue_curve_kind_code_hue_fx, 0)
        ]
        return Self(Hue_curve_parameters.standard.with { $0.style = style }, tables: [(\.curves, ColorTable(knots: kinds.map { curves[$0.kind] ?? [] }, periods: kinds.map(\.period)))], members)
    }

    public static func channelCurve(_ samples: [SIMD3<Float>], over domain: ClosedRange<Float> = 0...1, hueAdjusted: Bool = false) -> Self {
        let rows = samples.map { sample in SIMD4(sample, 1) }.chunks(ofCount: 4096).map { row in Array(row) }
        let record = Channel_curve_parameters(length: samples.count < 2 ? 0 : samples.count, domain: domain).with { $0.hue_adjust = hueAdjusted ? 1 : 0 }
        return Self(record, tables: [(\.table, ColorTable(rows))])
    }

    public static func cube(
        _ cube: ColorCube, keepingTone tone: Float = 0, color: Float = 0, extended: Bool = false, in space: imaging_working_space = .stored, _ members: FieldMember<Cube_parameters>...
    ) -> Self {
        let record = Cube_parameters(
            size: cube.size, minimum: cube.minimum, maximum: cube.maximum, interpolation: cube.interpolation, keptTone: tone, keptColor: color, isExtended: extended)
        return Self(record, in: space, tables: [(\.lattice, cube.table)], members)
    }

    public static func gradient(
        _ gradient: ColorGradient, lightness: ClosedRange<Float> = 0...1, offset: Float = 0, samples: Int = 256, _ members: FieldMember<Ramp_parameters>...
    ) -> Self {
        let count = min(max(samples, 2), 4096)
        let sampled = (0..<count).compactMap { index in gradient.color(at: Double(index) / Double(count - 1))?.linearRGBA(.sRGB) }
        let colors = sampled.isEmpty ? [.zero] : sampled
        let record = Ramp_parameters.standard.with { ramp in (ramp.offset, ramp.darkest, ramp.lightest) = (offset, lightness.lowerBound, max(lightness.upperBound, lightness.lowerBound.nextUp)) }
        return Self(record, tables: [(\.colors, ColorTable([colors])), (\.opacity, ColorTable([colors.map { color in SIMD4(repeating: color.w) }]))], members)
    }

    public static let thermal: Self = {
        let colors: [SIMD3<Double>] = [SIMD3(0.05, 0.08, 0.35), SIMD3(0.10, 0.55, 0.78), SIMD3(0.95, 0.62, 0.12), SIMD3(1, 0.96, 0.85)]
        return .gradient(ColorGradient(colors: colors.map { color in PerceptualColor(gamut: .sRGB, encoded: color) }, interpolation: .oklab))
    }()
}

// --- [COLOR]

extension ColorStep {
    public static func mixer(
        red: SIMD3<Float> = SIMD3(1, 0, 0), green: SIMD3<Float> = SIMD3(0, 1, 0), blue: SIMD3<Float> = SIMD3(0, 0, 1), offset: SIMD3<Float> = .zero, preserveLuminance: Bool = false
    ) -> Self {
        let weights = Gamut.sRGB.luminanceWeights
        let correction = preserveLuminance ? weights - (red * weights.x + green * weights.y + blue * weights.z) : .zero
        let black = preserveLuminance ? offset - SIMD3(repeating: simd_dot(weights, offset)) : offset
        return Self(Affine_parameters(simd_float3x3(red + correction, green + correction, blue + correction).transpose, offset: black))
    }

    public static func whiteBalance(neutral: PerceptualColor) -> Self {
        let primaries = [SIMD3<Double>(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1)]
        return Self(Affine_parameters(simd_float3x3(primaries.map { primary in SIMD3<Float>(PerceptualColor(gamut: .sRGB, linear: primary).adapted(from: neutral).linear(.sRGB)) })))
    }

    public static func selective(
        turns: Float = 0, chroma: Float = 1, density: Float = 0, stops: Float = 0, tint: PerceptualColor = .clear, within field: Field? = nil, in hue: Imaging_hue_space = .imaging_hue_space_perceived,
        showing view: Imaging_selective_view = .imaging_selective_view_graded, style: Grading_style_parameters = .linear, _ members: FieldMember<Imaging_selective_grade>...
    ) -> Self {
        let record = Imaging_selective_grade(
            tint: tint.linearRGBA(.sRGB), turn: turns, chroma: chroma, density: density, stops: stops, space: hue, shown: view, fields: 0, canvas: .pixels,
            light: Light_weights(Gamut.sRGB.luminanceWeights), style: style, outside: 0)
        return Self(record, members + (field.map { field in [.varying(\.outside, following: Following(field.inverted))] } ?? []))
    }

    public static func inks(
        _ hues: [Float: Ink_change] = [:], whites: Ink_change = .init(), neutrals: Ink_change = .init(), blacks: Ink_change = .init(), reach: Float = 3, relative: Float = 0,
        monochrome: Float = 0, response: SIMD3<Float> = Gamut.sRGB.luminanceWeights, _ members: FieldMember<Selective_color_parameters>...
    ) -> Self {
        let ordered = hues.sorted { left, right in left.key < right.key }
        let families = ColorTable([ordered.map { hue in SIMD4(hue.value.ink.x, hue.value.ink.y, hue.value.ink.z, hue.value.black) }, ordered.map { hue in SIMD4(hue.key, 0, 0, 0) }])
        let record = Selective_color_parameters(
            families: .init(), count: UInt32(ordered.count), whites: whites, neutrals: neutrals, blacks: blacks, luminance: .init(Gamut.sRGB.luminanceWeights), middle: 0.18, reach: reach,
            response: .init(response), monochrome: monochrome, relative: relative, reserved: 0)
        return Self(record, tables: [(\.families, families)], members)
    }

    public static func moves(_ moves: [Imaging_color_move], share: Float = 1, _ members: FieldMember<Imaging_color_moves>...) -> [Self] {
        let (moving, held) = moves.partitioned { move in identical(move.from, move.to) }
        let room = max(Int(Imaging_color_moves_limit.imaging_color_moves_limit_rows.rawValue) - held.count, 1)
        return moving.chunks(ofCount: room).map { chunk in
            Self(.moves, in: .light, record: AuthoredRecord(Imaging_color_moves(count: UInt32(held.count + chunk.count), share: share), members), rows: Data(of: held + chunk))
        }
    }

    public static func nightVision(candela: Float = 0.1, share: Float = 1, cast: SIMD2<Float> = SIMD2(repeating: 0.25), _ members: FieldMember<Night_sight>...) -> Self {
        Self(night_sight_moonlit.with { sight in (sight.candela, sight.share, sight.cast) = (candela, share, cast) }, members)
    }

    public static func fill(
        _ color: PerceptualColor, mode: Blending_mode_code = .blending_mode_code_normal, in space: BlendingSpace = .display(), seed: UInt32 = 1, _ members: FieldMember<Color_fill>...
    ) -> Self {
        let light = SIMD3<Float>(space == .signal ? color.encoded(.sRGB) : color.linear(.sRGB))
        let record = Color_fill(color: SIMD4(light * Float(color.alpha), Float(color.alpha)), blending: space.blending(mode), seed: seed)
        return Self(record, in: space == .signal ? .stored : .light, members)
    }
}

// --- [TONE]

extension ColorStep {
    public static func tone(_ curve: ToneCurve, peak: Float = 1, preserveHue: Float = 0, inverted: Bool = false, in space: imaging_working_space = .light) -> Self {
        let shared = { (mirrored: Bool) in Tone_curve_parameters(preserveHue: min(max(preserveHue, 0), 1), peak: max(peak, .ulpOfOne), isMirrored: mirrored, isInverted: inverted) }
        switch curve {
        case .aces: return Self(tone_curve_aces_fitted(shared(false)), in: space)
        case .neutral: return Self(shared(false), in: space)
        case .reinhard(let white): return Self(tone_curve_reinhard(shared(true), white), in: space)
        case .filmic(let white, let shoulder, let linear, let angle, let toe, let numerator, let denominator):
            let record = tone_curve_hable(shared(false), shoulder, linear, angle, max(toe, .ulpOfOne), numerator, max(denominator, .ulpOfOne), max(white, .leastNormalMagnitude))
            return Self(record, in: space)
        case .sigmoid(let contrast, let skew, let black):
            return Self(Tone_curve_sigmoid_parameters(contrast: contrast, skew: skew, black: black, white: max(peak, .ulpOfOne)).with { $0.tone_curve = shared(false) }, in: space)
        case .segmented(let strength, let toe, let stops, let shoulder, let angle, let gamma):
            let record = Tone_curve_segmented_parameters(toeStrength: strength, toeLength: toe, shoulderStops: stops, shoulderLength: shoulder, shoulderAngle: angle, gamma: gamma)
            return Self(record.with { $0.tone_curve = shared(false) }, in: space)
        case .logarithmic(let white, let bias):
            return Self(Tone_curve_logarithmic_parameters(statistic: .init(), tone_curve: shared(false), white: white, bias: bias), in: space)
        }
    }

    public static func display(peak: Float, from source: Float = 1_000, white: Float = 203, black: Float = 0, knee: Float = 0.5, _ members: FieldMember<Eetf_parameters>...) -> Self {
        let (mastered, shown, paper) = (max(source, .ulpOfOne), max(peak, .ulpOfOne), max(white, .ulpOfOne))
        return Self(Eetf_parameters(source: mastered, peak: shown, black: min(max(black, 0), 1), knee_offset: knee, signal: .init(white: paper, peak: shown)), members)
    }

    public static func gamut(compressing share: Float = 0.25, from onset: Float = 0.65, _ members: FieldMember<Gamut_compression_parameters>...) -> Self {
        let threshold = 1 + (min(max(onset, 0), 0.999) - 1) * min(max(share, 0), 1)
        return Self(Gamut_compression_parameters(threshold: .init(SIMD3(repeating: threshold)), scale: .init(SIMD3(repeating: 1 - threshold)), power: 1, inverted: 0), members).share(share > 0 ? 1 : 0)
    }

    public static func gamut(from source: Gamut, to target: Gamut, onset: Float = 0.8, peak: Float = 1, inverted: Bool = false, _ members: FieldMember<Imaging_gamut_fit>...) -> Self {
        Self(Imaging_gamut_fit(source: .init(source), target: .init(target), onset: onset, peak: peak, inverted: inverted ? 1 : 0), members)
    }

    public static let gamutCheck = Self(.gamut_check, in: .light, record: AuthoredRecord(UInt32.zero))
    public static let withoutNegatives = Self(.negative_desaturation, in: .light, record: AuthoredRecord(UInt32.zero))

    public static func transfer(_ curve: shading_transfer, inverted: Bool = false, in space: imaging_working_space = .light) -> Self {
        Self(Imaging_transfer(curve: curve, inverted: inverted ? 1 : 0), in: space)
    }

    public static func quantized(
        levels: Float = 6, amount: Float = 0.85, by pattern: Dither_parameters = .init(.threshold_code_sequence, period: 1), thresholds: ColorTable = .empty, evenness: Float = 0, keptHue: Float = 0,
        curve: shading_transfer = .sRGB, in space: imaging_working_space = .stored, _ members: FieldMember<Quantized>...
    ) -> Self {
        let record = Quantized(
            max_code: min(max(levels, 2), 65_536) - 1, amount: max(amount, 0), evenness: min(max(evenness, 0), 1), kept_hue: min(max(keptHue, 0), 1), curve: curve, mixture: 0, dither: pattern)
        return Self(record, in: space, tables: [(\.dither.thresholds, thresholds)], members)
    }

    public static func film(_ stock: FilmStock) -> Self { Self(Film_parameters(), tables: [(\.table, ColorTable(stock))]) }
}

// --- [MATTES]

extension ColorStep {
    public static func key(
        _ backings: PerceptualColor..., balance: Float = 0.5, subject: Float = 0.1, backing: Float = 0.9, spill: Float = 0.5, light: PerceptualColor = .black,
        members: [FieldMember<imaging_screen_key>] = []
    ) -> Self {
        var record = imaging_screen_key()
        let lights = backings.map { color in packed_float3(SIMD3<Float>(color.linear(.sRGB))) } + repeatElement(packed_float3(), count: 4)
        record.backings = (lights[0], lights[1], lights[2], lights[3])
        record.count = UInt32(min(backings.count, Int(imaging_screen_key_limit.backings.rawValue)))
        (record.balance, record.subject, record.backing, record.spill, record.light) = (balance, subject, backing, spill, .init(SIMD3<Float>(light.linear(.sRGB))))
        return Self(record, members)
    }

    public static func matte(
        at threshold: Float = 0.5, softness: Float = 0.05, foreground: PerceptualColor = .white, background: PerceptualColor = .clear, _ members: FieldMember<Threshold_matte>...
    ) -> Self { Self(Threshold_matte(at: threshold, softness: softness, foreground: foreground, background: background), members) }
}

// --- [RECORDS] -------------------------------------------------------------------------

extension Affine_parameters: ColorStepRecord { public static let code = imaging_color_step_code.affine }
extension Range_parameters: ColorStepRecord { public static let code = imaging_color_step_code.range }
extension Imaging_exposure: ColorStepRecord { public static let code = imaging_color_step_code.exposure }
extension Primary_parameters: ColorStepRecord { public static let code = imaging_color_step_code.primary }
extension Cdl_parameters: ColorStepRecord { public static let code = imaging_color_step_code.cdl }
extension Wheels_parameters: ColorStepRecord { public static let code = imaging_color_step_code.wheels }
extension Tone_parameters: ColorStepRecord { public static let code = imaging_color_step_code.tone_zones }
extension Rgb_curve_parameters: ColorStepRecord { public static let code = imaging_color_step_code.rgb_curve }
extension Hue_curve_parameters: ColorStepRecord { public static let code = imaging_color_step_code.hue_curve }
extension Imaging_selective_grade: ColorStepRecord { public static let code = imaging_color_step_code.selective_grade }
extension Selective_color_parameters: ColorStepRecord { public static let code = imaging_color_step_code.selective_color }
extension Ramp_parameters: ColorStepRecord { public static let code = imaging_color_step_code.ramp }
extension Cube_parameters: ColorStepRecord { public static let code = imaging_color_step_code.cube }
extension Channel_curve_parameters: ColorStepRecord { public static let code = imaging_color_step_code.channel_curve }
extension Night_sight: ColorStepRecord { public static let code = imaging_color_step_code.night_vision }
extension Gamut_compression_parameters: ColorStepRecord { public static let code = imaging_color_step_code.gamut_compression }
extension Imaging_gamut_fit: ColorStepRecord { public static let code = imaging_color_step_code.gamut_fit }
extension Eetf_parameters: ColorStepRecord { public static let code = imaging_color_step_code.eetf }
extension Imaging_transfer: ColorStepRecord { public static let code = imaging_color_step_code.transfer }
extension Tone_curve_sigmoid_parameters: ColorStepRecord { public static let code = imaging_color_step_code.tone_sigmoid }
extension Tone_curve_rational_parameters: ColorStepRecord { public static let code = imaging_color_step_code.tone_rational }
extension Tone_curve_segmented_parameters: ColorStepRecord { public static let code = imaging_color_step_code.tone_segmented }
extension Tone_curve_logarithmic_parameters: ColorStepRecord { public static let code = imaging_color_step_code.tone_logarithmic }
extension Tone_curve_parameters: ColorStepRecord { public static let code = imaging_color_step_code.tone_neutral }
extension Color_fill: ColorStepRecord { public static let code = imaging_color_step_code.fill }
extension imaging_screen_key: ColorStepRecord { public static let code = imaging_color_step_code.screen_key }
extension Threshold_matte: ColorStepRecord { public static let code = imaging_color_step_code.threshold_matte }
extension Quantized: ColorStepRecord { public static let code = imaging_color_step_code.quantized }
extension Channels_parameters: ColorStepRecord { public static let code = imaging_color_step_code.channels }
extension Film_parameters: ColorStepRecord { public static let code = imaging_color_step_code.film }
extension Lens_vignette: ColorStepRecord { public static let code = imaging_color_step_code.lens_vignette }

// --- [VALUES] --------------------------------------------------------------------------

extension Threshold_matte {
    package init(at threshold: Float, softness: Float, foreground: PerceptualColor, background: PerceptualColor) {
        self.init(
            foreground: foreground.linearRGBA(.sRGB, premultiplied: true), background: background.linearRGBA(.sRGB, premultiplied: true), threshold: min(max(threshold, 0), 1),
            softness: min(max(softness, 0), 1), luminance: .init(Gamut.sRGB.luminanceWeights))
    }
}

extension BlendingSpace {
    package func blending(_ mode: Blending_mode_code) -> Blending_parameters {
        switch Result(catching: { () throws(RenderingError) in try parameters(mode) }) {
        case .success(let stated): stated
        case .failure: Blending_parameters(mode: mode, space: .blending_space_code_display, white: 1, grey: 0, latitude: 0, luminance: .init(Gamut.sRGB.luminanceWeights))
        }
    }
}

extension metal_working_gamut {
    fileprivate init(_ gamut: Gamut) {
        let axes = [SIMD3<Double>(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1)]
        let toXYZ = simd_float3x3(axes.map { axis in SIMD3<Float>(PerceptualColor(gamut: gamut, linear: axis).xyz) })
        let fromXYZ = simd_float3x3(axes.map { axis in SIMD3<Float>(PerceptualColor(xyz: axis).linear(gamut)) })
        self.init(to_xyz: .init(toXYZ), from_xyz: .init(fromXYZ))
    }
}

extension imaging_color_step_code { internal var function: String { unsafe String(cString: imaging_color_step_name(self)) } }

extension Data { internal init(of values: [some BitwiseCopyable]) { self = values.withUnsafeBytes { bytes in unsafe Data(bytes) } } }
