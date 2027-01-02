internal import Algorithms
public import Color
internal import Containers
internal import Encoding
package import Foundation
public import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import ParametersLayout
public import Rendering
public import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

// --- [TABLES]

public struct ColorTable: Equatable, Sendable {
    public static let empty = Self(width: 0, texels: [])

    private let samples: FieldPicture.Samples

    public init(_ rows: [[SIMD4<Float>]]) { self.init(rows, width: rows.lazy.map(\.count).max() ?? 0) }

    private init(_ rows: [[SIMD4<Float>]], width: Int) {
        let texels =
            rows.count == 1
            ? rows[0]
            : [SIMD4<Float>](capacity: width * rows.count) { output in
                rows.forEach { row in
                    row.forEach { output.append($0) }
                    output.append(repeating: .zero, count: width - row.count)
                }
            }
        self.init(width: width, texels: texels)
    }

    public init(_ table: FilmTable) { self.init(width: FilmTable.extent.width, texels: table.samples) }

    public init(width: Int, samples: Span<SIMD4<Float>>) throws(RenderingError) {
        try RenderingError.require(Self.fits(width: width, count: samples.count), .parameters)
        self.init(width: width, texels: samples.indices.map { samples[$0] })
    }

    public init?(_ picture: FieldPicture) throws(RenderingError) {
        switch try picture.numbers() {
        case let samples?: self.samples = samples
        case nil: return nil
        }
    }

    init(width: Int, texels: [SIMD4<Float>]) { samples = .init(texels: texels, width: width) }

    public var width: Int { samples.width }
    public var height: Int { samples.height }
    public var texels: Span<SIMD4<Float>> { samples.texels.span }

    fileprivate init(knots curves: [([SIMD3<Float>], Float?)]) {
        self.init(
            curves.map { points, period -> [SIMD4<Float>] in
                let knots = points.lazy.filter(\.isFinite).uniqued(on: \.x).sorted { left, right in left.x < right.x }
                let head = SIMD4<Float>(Float(knots.count), period ?? 0, period == nil ? 0 : 1, 0)
                return [head] + knots.map { knot in SIMD4(knot, 0) }
            })
    }

    private var stride: Int { MemoryLayout<imaging_step_table>.stride + samples.byteCount }

    package static func bytes(of tables: some Collection<Self>) -> Data {
        var bytes = Data(capacity: tables.reduce(0) { size, table in size + table.stride })
        tables.forEach { table in
            let head = imaging_step_table(stride: UInt32(clamping: table.stride), width: UInt32(clamping: table.width), height: UInt32(clamping: table.height), reserved: 0)
            withUnsafeBytes(of: head) { header in unsafe bytes.append(contentsOf: header) }
            table.texels.withUnsafeBytes { texels in unsafe bytes.append(contentsOf: texels) }
        }
        return bytes
    }

    static let capacity = (Int(UInt32.max) - MemoryLayout<imaging_step_table>.stride) / MemoryLayout<SIMD4<Float>>.stride

    private static func fits(width: Int, count: Int) -> Bool { count <= capacity && (count == 0 ? width == 0 : width > 0 && count.isMultiple(of: width)) }

    fileprivate var isWhole: Bool { Self.fits(width: width, count: samples.texels.count) }
}

extension ColorTable: Codable {
    private enum CodingKeys: CodingKey { case width, texels }

    public init(from decoder: any Decoder) throws(any Error) {
        switch try decoder.singleValueContainer().decodeIfMatching([[SIMD4<Float>]].self) {
        case let rows?:
            let width = rows.lazy.map(\.count).max() ?? 0
            try RenderingError.require(width <= Self.capacity / max(rows.count, 1), .malformed, at: "texels", stating: "The rows exceed the color table capacity")
            self.init(rows, width: width)
        case nil:
            let stated = try decoder.container(keyedBy: CodingKeys.self)
            let (width, bytes) = (try stated.decode(Int.self, forKey: .width), try stated.decode(Data.self, forKey: .texels))
            let size = MemoryLayout<SIMD4<Float>>.stride
            try RenderingError.require(
                bytes.count.isMultiple(of: size) && Self.fits(width: width, count: bytes.count / size), .malformed, at: "texels", stating: "A table holds 4 numbers a texel, in rows of its width")
            let span = bytes.bytes
            self.init(width: width, texels: (0..<(span.byteCount / size)).map { index in span.load(fromByteOffset: index * size, as: SIMD4<Float>.self) })
        }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        switch samples.texels.count {
        case ...1_024:
            var stated = encoder.unkeyedContainer()
            try samples.texels.chunks(ofCount: max(width, 1)).forEach { row in
                var values = stated.nestedUnkeyedContainer()
                try values.encode(contentsOf: row)
            }
        case _:
            var stated = encoder.container(keyedBy: CodingKeys.self)
            try stated.encode(samples.width, forKey: .width)
            try stated.encode(samples.texels.withUnsafeBytes { bytes in unsafe Data(bytes) }, forKey: .texels)
        }
    }
}

// --- [STEPS]

public protocol ColorStepRecord: ColorRecord, NativeRecord {}

public struct ColorStep: Equatable, Sendable {
    let code: imaging_color_step_code
    private let body: AuthoredRecord
    private let space: imaging_working_space
    private let tables: [ColorTable]
    private let moves: [imaging_color_move]
    private var mix: Varying = 1

    public init<Record: ColorStepRecord & BitwiseCopyable>(_ record: Record, in space: imaging_working_space = .light, tables: [ColorTable] = [], _ members: [FieldMember<Record>] = []) {
        self.init(Record.code, in: space, AuthoredRecord(record, members), tables: tables)
    }

    init(_ code: imaging_color_step_code, in space: imaging_working_space = .light, _ body: AuthoredRecord, tables: [ColorTable] = [], moves: [imaging_color_move] = []) {
        (self.code, self.space, self.tables, self.moves) = (code, space, tables, moves)
        self.body = code == .color_moves ? body.setting(\imaging_color_moves.count, to: UInt32(moves.count)) : body
    }

    package var refusal: RenderingError.Refusal? {
        let isDrawn = unsafe imaging_color_operation_of(code).runs
        let refused =
            isDrawn ? "A table of this step holds rows of unequal length, or more than a step takes" : "The step runs in a program over a texture, and one function draws all steps of an effect"
        return isDrawn && tables.allSatisfy(\.isWhole) ? nil : .init(.unfit, at: code.function, stating: refused)
    }

    package var authored: AuthoredRecord {
        let base = tables.isEmpty ? self.body : self.body.followed(by: RecordRows(bytes: ColorTable.bytes(of: tables)))
        let body = moves.isEmpty ? base : base.followed(by: RecordRows(moves))
        let stride = MemoryLayout<imaging_color_step>.stride + RecordArena.aligned(body.bytes.count)
        let kept = mix.follows.map { mask in [FieldMember<imaging_color_step>.varying(\.kept, following: mask.scaled(from: 1, to: 1 - mix.value))] } ?? []
        return AuthoredRecord(imaging_color_step(stride: UInt32(clamping: stride), code: code, space: space, kept: Float(1 - mix.value)), kept).followed(by: body)
    }

    public consuming func share(_ share: Double) -> Self {
        mix.value = share
        return self
    }

    public consuming func limited(to mask: Following) -> Self {
        mix.follows = mask
        return self
    }
}

// --- [LIGHT]

extension ColorStep {
    public static func exposure(stops: SIMD3<Float>, _ members: FieldMember<imaging_exposure_stops>...) -> Self { Self(imaging_exposure_stops(stops: .init(stops)), members) }
    public static func exposure(stops: Float, _ members: FieldMember<imaging_exposure_stops>...) -> Self { Self(imaging_exposure_stops(stops: .init(SIMD3(repeating: stops))), members) }

    public static func primary(
        lift: SIMD3<Float> = .zero, gamma: SIMD3<Float> = .one, gain: SIMD3<Float> = .one, saturation: Float = 1, vibrance: Float = 0, preserveHue: Float = 0,
        _ members: FieldMember<imaging_primary>...
    ) -> Self {
        let power = simd_max(gamma, SIMD3(repeating: .leastNormalMagnitude))
        let scale = pow(simd_max(gain, .zero), 1 / power)
        let record = imaging_primary(
            offset: .init(.zero), anchor: 0, scale: .init(scale), black: 0, white: 1, power: .init(power), luminance: .luminance, saturation: saturation, vibrance: vibrance, clamp_black: -.infinity,
            clamp_white: .infinity, lift: .init(lift), preserve_hue: preserveHue)
        return Self(record, members)
    }

    public static func range(gain: Float = 1, offset: Float = 0, within bounds: ClosedRange<Float> = -.infinity...(.infinity), _ members: FieldMember<imaging_range>...) -> Self {
        Self(imaging_range(gain: gain, offset: offset, low: bounds.lowerBound, high: bounds.upperBound), members)
    }

    public static func cdl(
        slope: SIMD3<Float> = .one, offset: SIMD3<Float> = .zero, power: SIMD3<Float> = .one, saturation: Float = 1, clamped: Bool = false, inverted: Bool = false,
        in space: imaging_working_space = .logarithm, _ members: FieldMember<imaging_cdl>...
    ) -> Self {
        let record = imaging_cdl(inverted: inverted ? 1 : 0, clamps: clamped ? 1 : 0, slope: .init(slope), offset: .init(offset), power: .init(power), saturation: saturation, luma: .luminance)
        return Self(record, in: space, members)
    }

    public static func wheels(
        shadows: SIMD3<Float> = .one, midtones: SIMD3<Float> = .one, highlights: SIMD3<Float> = .one, global: SIMD3<Float> = .one, saturation: SIMD3<Float> = .one,
        crossing: (shadowsEnd: Float, highlightsStart: Float, highlightsEnd: Float) = (0.3, 0.55, 1), _ members: FieldMember<imaging_wheels>...
    ) -> Self {
        let record = imaging_wheels(
            global: .init(global), shadows: .init(shadows), midtones: .init(midtones), highlights: .init(highlights), shadows_end: crossing.shadowsEnd, highlights_start: crossing.highlightsStart,
            highlights_end: crossing.highlightsEnd, luminance: .luminance, saturation: .init(saturation))
        return Self(record, members)
    }

    public static func zones(_ zones: imaging_tone_zones, style: imaging_grading_settings = .linear) -> Self {
        let width = Int(imaging_tone_table_width)
        var texels = [SIMD4<Float>](repeating: .zero, count: width * Int(imaging_tone_table_rows))
        let count = texels.withUnsafeMutableBufferPointer { texels in unsafe imaging_tone_zones_table(zones, style.style, texels.baseAddress.unsafelyUnwrapped) }
        texels.removeLast(texels.count - SIMD4<Float>.scalarCount * width * Int(count))
        return Self(imaging_tone(zones: .init(), style: style, zone_count: count), tables: [ColorTable(width: texels.isEmpty ? 0 : width, texels: texels)])
    }

    public static func vignette(_ look: imaging_vignette, color: PerceptualColor = .black, _ members: FieldMember<imaging_vignette>...) -> Self {
        let light = color.linearRGBA(.sRGB)
        return Self(look.with { look in look.opacity *= light.w }, tables: [ColorTable([[SIMD4(SIMD3(light.x, light.y, light.z), 1)]])], members)
    }

    public static func vignette(
        _ strength: Float = 0.45, reach: Float = 2.2, color: PerceptualColor = .black, center: SIMD2<Float> = SIMD2(repeating: 0.5), roundness: Float = 1, highlights: Float = 0, barrel: Float = 0,
        _ members: FieldMember<imaging_vignette>...
    ) -> Self {
        var lens = imaging_lens()
        lens.pupil.barrel = barrel
        let light = color.linearRGBA(.sRGB)
        let record = imaging_vignette(
            color: .init(), shape: .init(), lens: lens, falloff: 0, opacity: strength * light.w, strength: reach, highlights: highlights, window: .init(x: 1, y: max(roundness, .ulpOfOne)),
            center: .init(x: 0.5 - center.x, y: center.y - 0.5))
        return Self(record, tables: [ColorTable([[SIMD4(SIMD3(light.x, light.y, light.z), 1)]])], members)
    }
}

// --- [CURVES]

extension ColorStep {
    public static let thermal: Self = {
        let colors: [SIMD3<Double>] = [SIMD3(0.05, 0.08, 0.35), SIMD3(0.10, 0.55, 0.78), SIMD3(0.95, 0.62, 0.12), SIMD3(1, 0.96, 0.85)]
        return .gradient(ColorGradient(colors: colors.map { color in PerceptualColor(gamut: .sRGB, encoded: color) }, interpolation: .oklab))
    }()

    public static func curves(
        red: [SIMD3<Float>] = [], green: [SIMD3<Float>] = [], blue: [SIMD3<Float>] = [], master: [SIMD3<Float>] = [], preserveHue: Float = 0, style: imaging_grading_settings = .video,
        _ members: FieldMember<imaging_rgb_curve>...
    ) -> Self {
        let table = ColorTable(knots: [red, green, blue, master].map { ($0, nil) })
        return Self(imaging_rgb_curve(curves: .init(), style: style, preserve_hue: preserveHue), tables: [table], members)
    }

    public static func hueCurves(_ curves: [imaging_hue_curve_kind: [SIMD3<Float>]], style: imaging_grading_settings = .linear, _ members: FieldMember<imaging_hue_curve>...) -> Self {
        let kinds: [(kind: imaging_hue_curve_kind, period: Float?)] = [
            (.hue_vs_hue, 1), (.hue_vs_saturation, 0), (.hue_vs_luma, 0), (.luma_vs_saturation, nil), (.saturation_vs_saturation, nil), (.luma_vs_luma, nil), (.saturation_vs_luma, nil),
            (.hue_effects, 0)
        ]
        let table = ColorTable(knots: kinds.map { kind, period in (curves[kind] ?? [], period) })
        return Self(imaging_hue_curve(curves: .init(), style: style, luminance: .luminance), tables: [table], members)
    }

    public static func channelCurve(_ samples: [SIMD3<Float>], over domain: ClosedRange<Float> = 0...1, hueAdjusted: Bool = false) -> Self {
        channelCurve(samples, minimum: SIMD3(repeating: domain.lowerBound), maximum: SIMD3(repeating: domain.upperBound), hueAdjusted: hueAdjusted)
    }

    public static func channelCurve(_ samples: [SIMD3<Float>], minimum: SIMD3<Float>, maximum: SIMD3<Float>, hueAdjusted: Bool = false) -> Self {
        let table = ColorTable(width: samples.count, texels: samples.map { sample in SIMD4(sample, 1) })
        let record = imaging_channel_curve(
            table: .init(), domain_minimum: .init(minimum), domain_maximum: .init(maximum), red: .init(), green: .init(), blue: .init(),
            length: samples.count < 2 ? 0 : UInt32(clamping: samples.count), flags: [], hue_adjust: hueAdjusted ? 1 : 0)
        return Self(record, tables: [table])
    }

    public static func cube(
        _ cube: ColorCube, keepingTone tone: Float = 0, color: Float = 0, extended: Bool = true, in space: imaging_working_space = .display, _ members: FieldMember<imaging_cube>...
    ) -> Self {
        let record = imaging_cube(size: cube.size, minimum: cube.minimum, maximum: cube.maximum, interpolation: cube.interpolation, keptTone: tone, keptColor: color, isExtended: extended)
        return Self(record, in: space, tables: [cube.table], members)
    }

    public static func gradient(_ gradient: ColorGradient, lightness: ClosedRange<Float> = 0...1, offset: Float = 0, samples: Int = 256, _ members: FieldMember<imaging_ramp>...) -> Self {
        let sampled = gradient.mapSamples(count: max(samples, 2)) { color in color.linearRGBA(.sRGB) }
        let colors = sampled.isEmpty ? [.zero] : sampled
        let record = imaging_ramp(
            luminance: .luminance, offset: offset, darkest: lightness.lowerBound, lightest: max(lightness.upperBound, lightness.lowerBound.nextUp), colors: .init(), opacity: .init())
        return Self(record, tables: [ColorTable([colors]), ColorTable([colors.map { color in SIMD4(repeating: color.w) }])], members)
    }
}

// --- [COLOR]

extension ColorStep {
    public static func mixer(
        red: SIMD3<Float> = SIMD3(1, 0, 0), green: SIMD3<Float> = SIMD3(0, 1, 0), blue: SIMD3<Float> = SIMD3(0, 0, 1), offset: SIMD3<Float> = .zero, preserveLuminance: Bool = false
    ) -> Self {
        let weights = Gamut.sRGB.luminanceWeights
        let correction = preserveLuminance ? weights - (red * weights.x + green * weights.y + blue * weights.z) : .zero
        let black = preserveLuminance ? offset - SIMD3(repeating: simd_dot(weights, offset)) : offset
        return Self(imaging_affine(simd_double3x3(rows: [red, green, blue].map { row in SIMD3<Double>(row + correction) }), offset: black))
    }

    public static func whiteBalance(neutral: PerceptualColor) -> Self { Self(imaging_affine(Gamut.sRGB.fromXYZ * neutral.adaptation() * Gamut.sRGB.toXYZ)) }

    public static func selective(
        turns: Float = 0, chroma: Float = 1, density: Float = 0, stops: Float = 0, tint: PerceptualColor = .clear, within field: Field? = nil, in hue: imaging_hue_space = .perceived,
        showing view: imaging_selective_view = .graded, style: imaging_grading_settings = .linear, _ members: FieldMember<imaging_selective_grade>...
    ) -> Self {
        let record = imaging_selective_grade(
            tint: tint.linearRGBA(.sRGB), turn: turns, chroma: chroma, density: density, stops: stops, space: hue, shown: view, fields: 0, canvas: .pixels, light: .init(rgb: .luminance),
            working: shading_color_gamut.rec709, style: style, outside: 0)
        return Self(record, members + (field.map { field in [.varying(\.outside, following: Following(field.inverted))] } ?? []))
    }

    public static func inks(
        _ hues: [Float: imaging_ink_change] = [:], whites: imaging_ink_change = .init(), neutrals: imaging_ink_change = .init(), blacks: imaging_ink_change = .init(), reach: Float = 3,
        relative: Float = 0, monochrome: Float = 0, response: SIMD3<Float> = Gamut.sRGB.luminanceWeights, _ members: FieldMember<imaging_selective_color>...
    ) -> Self {
        let turns: [Float] = [-1, 0, 1]
        let around: [(hue: Float, change: imaging_ink_change)] = turns.flatMap { turn in hues.map { hue, change in (hue + turn, change) } }
        let curves = [\packed_float3.x, \.y, \.z].map { ink in around.map { hue, change in SIMD3<Float>(hue, change.ink[keyPath: ink] + change.black, 0) } }
        let record = imaging_selective_color(
            families: .init(), whites: whites, neutrals: neutrals, blacks: blacks, luminance: .luminance, middle: 0.18, reach: reach, response: .init(response), monochrome: monochrome,
            relative: relative)
        return Self(record, tables: [ColorTable(knots: curves.map { ($0, 0) })], members)
    }

    public static func moves(_ moves: [imaging_color_move], share: Float = 1, _ members: FieldMember<imaging_color_moves>...) throws(RenderingError) -> [Self] {
        let (moving, held) = moves.partitioned { move in identical(move.from, move.to) }
        let most = Int(imaging_color_moves_limit.rows.rawValue)
        try RenderingError.require(moving.isEmpty || held.count < most, .capacity(held.count + 1, limit: most))
        return moving.chunks(ofCount: max(most - held.count, 1)).map { chunk in Self(.color_moves, AuthoredRecord(imaging_color_moves(count: 0, share: share), members), moves: held + chunk) }
    }

    public static func nightVision(candela: Float = 0.1, share: Float = 1, cast: SIMD2<Float> = SIMD2(repeating: 0.25), _ members: FieldMember<imaging_night_sight>...) -> Self {
        Self(imaging_night_sight.moonlit.with { sight in (sight.candela, sight.share, sight.cast, sight.working) = (candela, share, cast, shading_color_gamut.rec709) }, members)
    }

    public static func fill(
        _ color: PerceptualColor, mode: shading_blend_mode = .normal, in space: BlendingSpace = .display(), seed: UInt32 = 1, _ members: FieldMember<imaging_color_fill>...
    ) throws(RenderingError) -> Self {
        let stated = color.linear(.sRGB)
        let light = SIMD3<Float>(space == .signal ? Gamut.sRGB.encode(stated, mirrored: false) : stated)
        let record = imaging_color_fill(color: SIMD4(light * Float(color.alpha), Float(color.alpha)), blending: try space.parameters(mode), seed: seed)
        return Self(record, in: space == .signal ? .display : .light, members)
    }
}

// --- [TONE]

extension ColorStep {
    public static let gamutCheck = Self(.gamut_check, AuthoredRecord(UInt32.zero))
    public static let withoutNegatives = Self(.negative_desaturation, AuthoredRecord(UInt32.zero))

    public static func display(
        peak: Float, from source: Float = shading_dynamic_range.standard.peak, white: Float = shading_dynamic_range.standard.white, black: Float = 0, knee: Float = 0.5,
        _ members: FieldMember<imaging_eetf>...
    ) -> Self { Self(imaging_eetf(source: source, peak: peak, black: black, knee_offset: knee, white: max(white, .ulpOfOne)), members) }

    public static func aces(
        peak: Float = 100, showing limit: shading_color_gamut = shading_color_gamut.rec709, white: Float = 100, inverted: Bool = false, using renderer: Renderer
    ) async throws(RenderingError) -> [Self] {
        try RenderingError.require((1...10_000).contains(peak) && white > 0 && white.isFinite, .parameters)
        let rendering = imaging_aces_rendering_for(peak, limit)
        let (width, height) = (Int(imaging_aces_table_width), Int(imaging_aces_table_rows))
        let hues = try renderer.device.texture(width: width, height: height, storage: .shared)
        let table = Pass.Plan(unsafe imaging_aces_table_plan, rendering, writing: [imaging_aces_table_role.table: .texture(hues)], library: .imaging)
        _ = try await table.run(label: "Imaging.ACES", on: renderer.offscreenRing())
        let step = Self(imaging_aces(tables: .init(), rendering: rendering, inverted: inverted ? 1 : 0), tables: [ColorTable(width: width, texels: try hues.rgba32FloatTexels())])
        return inverted
            ? [Self(imaging_affine(from: shading_color_gamut.rec709, to: limit, scale: white / 100)), step, Self(imaging_affine(from: shading_color_gamut.acescg, to: shading_color_gamut.rec709))]
            : [Self(imaging_affine(from: shading_color_gamut.rec709, to: shading_color_gamut.acescg)), step, Self(imaging_affine(from: limit, to: shading_color_gamut.rec709, scale: 100 / white))]
    }

    public static func gamut(compressing share: Float = 0.25, from onset: Float = 0.65, _ members: FieldMember<imaging_gamut_compression>...) -> Self {
        let (start, amount): (Float, Float) = (min(max(onset, 0), 0.999), min(max(share, 0), 1))
        let threshold: Float = 1 + (start - 1) * amount
        let rest: Float = 1 - threshold
        let parameters = imaging_gamut_compression(threshold: .init(SIMD3(repeating: threshold)), scale: .init(SIMD3(repeating: rest)), power: 1, inverted: 0)
        return Self(parameters, members).share(share > 0 ? 1 : 0)
    }

    public static func gamut(from source: Gamut, to target: Gamut, onset: Float = 0.8, peak: Float = 1, inverted: Bool = false, _ members: FieldMember<imaging_gamut_fit>...) -> Self {
        Self(imaging_gamut_fit(source: .init(source), target: .init(target), onset: onset, peak: peak, inverted: inverted ? 1 : 0), members)
    }

    public static func transfer(_ curve: shading_transfer, inverted: Bool = false, in space: imaging_working_space = .light) -> Self {
        Self(imaging_transfer(curve: curve, inverted: inverted ? 1 : 0), in: space)
    }

    public static func camera(_ curve: shading_transfer, _ primaries: shading_primaries, inverted: Bool = false) -> [Self] {
        let (codes, gamut) = (shading_transfer.sRGB.with { curve in curve.below = .continued }, shading_gamut(primaries))
        return inverted
            ? [Self(imaging_affine(from: shading_color_gamut.rec709, to: gamut)), .transfer(codes, inverted: true, in: .display), .transfer(curve, in: .display)]
            : [.transfer(curve, inverted: true, in: .display), .transfer(codes, in: .display), Self(imaging_affine(from: gamut, to: shading_color_gamut.rec709))]
    }

    public static func quantized(
        levels: Float = 6, into colors: [PerceptualColor] = [], mixing mixture: UInt32 = 0, amount: Float = 0.85, by pattern: imaging_dither_thresholds = .init(.sequence, period: 1),
        thresholds: ColorTable = .empty, evenness: Float = 0, keptHue: Float = 0, curve: shading_transfer = .sRGB, in space: imaging_working_space = .display,
        _ members: FieldMember<imaging_quantized>...
    ) -> Self {
        let record = imaging_quantized(max_code: levels - 1, amount: amount, evenness: evenness, kept_hue: keptHue, curve: curve, mixture: mixture, dither: pattern)
        return Self(record, in: space, tables: [thresholds, ColorTable([colors.map { color in color.linearRGBA(.sRGB) }])], members)
    }

    public static func film(_ table: FilmTable) -> Self { Self(imaging_film(), tables: [ColorTable(table)]) }
}

// --- [MATTES]

extension ColorStep {
    public static func key(
        _ backings: PerceptualColor..., balance: Float = 0.5, subject: Float = 0.1, backing: Float = 0.9, spill: Float = 0.5, light: PerceptualColor = .black,
        members: [FieldMember<imaging_screen_key>] = []
    ) throws(RenderingError) -> Self {
        var record = imaging_screen_key()
        let lights = backings.map { color in packed_float3(SIMD3<Float>(color.linear(.sRGB))) }
        record.count = try unsafe RecordLayout.copying(lights.span, into: &record.backings)
        (record.balance, record.subject, record.backing, record.spill, record.light) = (balance, subject, backing, spill, .init(SIMD3<Float>(light.linear(.sRGB))))
        return Self(record, members)
    }

    public static func matte(
        at threshold: Float = 0.5, softness: Float = 0.05, foreground: PerceptualColor = .white, background: PerceptualColor = .clear, _ members: FieldMember<imaging_threshold_matte>...
    ) -> Self { Self(imaging_threshold_matte(at: threshold, softness: softness, foreground: foreground, background: background), members) }
}

// --- [DOCUMENTS]

extension ColorStep: Codable {
    private static let records = Dictionary(
        uniqueKeysWithValues: ([
            imaging_affine.self, imaging_range.self, imaging_exposure_stops.self, imaging_primary.self, imaging_cdl.self, imaging_wheels.self, imaging_tone.self, imaging_rgb_curve.self,
            imaging_hue_curve.self, imaging_selective_grade.self, imaging_color_moves.self, imaging_selective_color.self, imaging_ramp.self, imaging_cube.self, imaging_channel_curve.self,
            imaging_night_sight.self, imaging_gamut_compression.self, imaging_gamut_fit.self, imaging_eetf.self, imaging_aces.self, imaging_transfer.self, imaging_tone_curve_sigmoid.self,
            imaging_tone_curve_rational.self, imaging_tone_curve_segmented.self, imaging_tone_curve_logarithmic.self, imaging_tone_curve.self, imaging_color_fill.self, imaging_screen_key.self,
            imaging_threshold_matte.self, imaging_quantized.self, imaging_channels.self, imaging_film.self, imaging_vignette.self
        ] as [any (ColorStepRecord & BitwiseCopyable).Type]).map { record in (record.function, record) })

    public init(from decoder: any Decoder) throws(any Error) {
        let (stated, parts) = (try JSONValue(from: decoder), DesignParts.of(decoder.userInfo))
        let name = stated["step"]?.text ?? ""
        let own = (stated.entries ?? [:]).filter { key, _ in !["step", "working_space", "mix", "tables", "moves"].contains(key) }
        func value<Value: Decodable>(_ key: String, default fallback: Value) throws(RenderingError) -> Value {
            try stated[key].map { entry throws(RenderingError) in try parts.decoded(from: entry, at: "\(name).\(key)") } ?? fallback
        }
        let tables: [ColorTable] = try value("tables", default: [])
        let moves: [imaging_color_move] = try value("moves", default: [])
        let most = Int(imaging_color_moves_limit.rows.rawValue)
        try RenderingError.require(moves.count <= most, .outside(0...Double(most)), at: "\(name).moves", stating: "One step moves up to \(most) colors")
        let whole = [Self.gamutCheck, .withoutNegatives].first { step in step.code.function == name }
        let step: (code: imaging_color_step_code, body: AuthoredRecord) =
            switch (Self.records[name], whole) {
            case (let record?, _): (record.code, try AuthoredRecord(own, as: record, by: parts))
            case (nil, let whole?): (whole.code, whole.body)
            case (nil, nil): throw RenderingError.refused(.init(.unknown, at: name, stating: "This build has no color step named \(name)"))
            }
        self.init(step.code, in: try parts.choice("working_space", of: stated) ?? .light, step.body, tables: tables, moves: moves)
        mix = try value("mix", default: 1)
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let (parts, name) = (DesignParts.of(encoder.userInfo), code.function)
        let own = Self.records[name] == nil ? [:] : try body.stated(by: parts)
        try JSONValue.object(own).stating([
            "step": .string(name), "working_space": space == .light ? nil : parts.encoded(space), "mix": mix == 1 ? nil : parts.encoded(mix), "tables": tables.isEmpty ? nil : parts.encoded(tables),
            "moves": moves.isEmpty ? nil : parts.encoded(moves)
        ]).encode(to: encoder)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_affine: ColorStepRecord, @retroactive Decodable, @retroactive Encodable, @retroactive Equatable {
    public static let code = imaging_color_step_code.affine
    public static let storage = measuredStorage
}

extension imaging_range: ColorStepRecord { public static let code = imaging_color_step_code.range }
extension imaging_exposure_stops: ColorStepRecord { public static let code = imaging_color_step_code.exposure }
extension imaging_primary: ColorStepRecord { public static let code = imaging_color_step_code.primary }
extension imaging_cdl: ColorStepRecord { public static let code = imaging_color_step_code.cdl }
extension imaging_wheels: ColorStepRecord { public static let code = imaging_color_step_code.wheels }
extension imaging_tone: ColorStepRecord { public static let code = imaging_color_step_code.tone }
extension imaging_rgb_curve: ColorStepRecord { public static let code = imaging_color_step_code.rgb_curve }

extension imaging_hue_curve: ColorStepRecord, @retroactive Decodable, @retroactive Encodable, @retroactive Equatable {
    public static let code = imaging_color_step_code.hue_curve
    public static let storage = measuredStorage
}

extension imaging_selective_grade: ColorStepRecord { public static let code = imaging_color_step_code.selective_grade }
extension imaging_color_moves: ColorStepRecord { public static let code = imaging_color_step_code.color_moves }
extension imaging_selective_color: ColorStepRecord { public static let code = imaging_color_step_code.selective_color }
extension imaging_ramp: ColorStepRecord { public static let code = imaging_color_step_code.ramp }
extension imaging_cube: ColorStepRecord { public static let code = imaging_color_step_code.cube }

extension imaging_channel_curve: ColorStepRecord, @retroactive Decodable, @retroactive Encodable, @retroactive Equatable {
    public static let code = imaging_color_step_code.channel_curve
    public static let storage = measuredStorage
}

extension imaging_night_sight: ColorStepRecord { public static let code = imaging_color_step_code.night_sight }
extension imaging_gamut_compression: ColorStepRecord { public static let code = imaging_color_step_code.gamut_compression }
extension imaging_gamut_fit: ColorStepRecord { public static let code = imaging_color_step_code.gamut_fit }
extension imaging_eetf: ColorStepRecord { public static let code = imaging_color_step_code.eetf }
extension imaging_aces: ColorStepRecord { public static let code = imaging_color_step_code.aces }
extension imaging_transfer: ColorStepRecord { public static let code = imaging_color_step_code.transfer }
extension imaging_tone_curve_sigmoid: ColorStepRecord { public static let code = imaging_color_step_code.tone_curve_sigmoid }
extension imaging_tone_curve_rational: ColorStepRecord { public static let code = imaging_color_step_code.tone_curve_rational }
extension imaging_tone_curve_segmented: ColorStepRecord { public static let code = imaging_color_step_code.tone_curve_segmented }
extension imaging_tone_curve_logarithmic: ColorStepRecord { public static let code = imaging_color_step_code.tone_curve_logarithmic }
extension imaging_tone_curve: ColorStepRecord { public static let code = imaging_color_step_code.tone_curve_neutral }
extension imaging_color_fill: ColorStepRecord { public static let code = imaging_color_step_code.color_fill }
extension imaging_screen_key: ColorStepRecord { public static let code = imaging_color_step_code.screen_key }
extension imaging_threshold_matte: ColorStepRecord { public static let code = imaging_color_step_code.threshold_matte }
extension imaging_quantized: ColorStepRecord { public static let code = imaging_color_step_code.quantized }

extension imaging_channels: ColorStepRecord, @retroactive Decodable, @retroactive Encodable, @retroactive Equatable {
    public static let code = imaging_color_step_code.channels
    public static let storage = measuredStorage
}

extension imaging_film: ColorStepRecord { public static let code = imaging_color_step_code.film }
extension imaging_vignette: ColorStepRecord { public static let code = imaging_color_step_code.vignette }

extension imaging_threshold_matte {
    package init(at threshold: Float, softness: Float, foreground: PerceptualColor, background: PerceptualColor) {
        self.init(
            foreground: foreground.linearRGBA(.sRGB, premultiplied: true), background: background.linearRGBA(.sRGB, premultiplied: true), threshold: threshold, softness: softness,
            luminance: .luminance)
    }
}

extension imaging_color_step_code { var function: String { unsafe String(cString: imaging_color_operation_of(self).name) } }
