public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
public import Foundation
public import Imaging
public import ImagingLayout
public import MaterialsLayout
internal import MemberwiseInit
internal import ParametersLayout
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct MaterialAppearance: Equatable, Sendable {
    public let record: imaging_appearance_measurement

    public var colors: [imaging_appearance_color] {
        withUnsafeBytes(of: record.colors) { bytes in unsafe Array(bytes.bindMemory(to: imaging_appearance_color.self).prefix(Int(record.color_count))) }
    }

    public static func == (one: Self, other: Self) -> Bool { identical(one.record, other.record) }
}

@MemberwiseInit(.public) public struct MaterialLook: Equatable, Sendable {
    public let appearance: MaterialAppearance
    public var picture: URL? = nil
    public var extent: SIMD2<Float> = .zero
}

// --- [DOCUMENTS] -----------------------------------------------------------------------

extension MaterialAppearance: Codable {
    private enum CodingKeys: CodingKey { case colors, octaves, finest, width }

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        func filled<Row, Rows>(_ rows: inout Rows, by key: CodingKeys, holding _: Row.Type) throws(any Error) -> UInt32 {
            let lanes = try fields.decode([Float].self, forKey: key)
            let size = lanes.count * MemoryLayout<Float>.stride
            return switch size <= MemoryLayout<Rows>.size && size.isMultiple(of: MemoryLayout<Row>.stride) {
            case true:
                withUnsafeMutableBytes(of: &rows) { rows in
                    lanes.withUnsafeBytes { bytes in unsafe rows.copyMemory(from: bytes) }
                    return UInt32(size / MemoryLayout<Row>.stride)
                }
            case false: throw DecodingError.dataCorruptedError(forKey: key, in: fields, debugDescription: "\(lanes.count) numbers fill no whole rows of an appearance")
            }
        }
        var record = imaging_appearance_measurement()
        let counts = try (filled(&record.colors, by: .colors, holding: imaging_appearance_color.self), filled(&record.octaves, by: .octaves, holding: imaging_appearance_octave.self))
        (record.color_count, record.octave_count) = counts
        (record.finest, record.width) = try (fields.decode(Float.self, forKey: .finest), fields.decode(Float.self, forKey: .width))
        self.record = record
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        func lanes<Row, Rows>(of rows: Rows, _ count: UInt32, holding _: Row.Type) -> [Float] {
            withUnsafeBytes(of: rows) { bytes in unsafe Array(bytes.bindMemory(to: Float.self).prefix(Int(count) * MemoryLayout<Row>.stride / MemoryLayout<Float>.stride)) }
        }
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(lanes(of: record.colors, record.color_count, holding: imaging_appearance_color.self), forKey: .colors)
        try fields.encode(lanes(of: record.octaves, record.octave_count, holding: imaging_appearance_octave.self), forKey: .octaves)
        try fields.encode(record.finest, forKey: .finest)
        try fields.encode(record.width, forKey: .width)
    }
}

extension MaterialLook {
    private struct Listing: Decodable {
        struct Row: Decodable {
            let appearance: MaterialAppearance
            let picture: String
            let extent: SIMD2<Float>
        }

        let stages: [String: [String: Row]]
        let chains: [String: Row]
    }

    static func listed(at file: URL) throws(RenderingError) -> [MaterialSearch.Origin: Self] {
        let listing = try RenderingError.bridging(as: { error in .libraryNotFound(file, error) }) { try JSONDecoder().decode(Listing.self, from: Data(contentsOf: file)) }
        let presets: [(MaterialSearch.Origin, Listing.Row)] = listing.stages.flatMap { stage, rows in rows.map { name, row in (.look(stage: stage, preset: name), row) } }
        let chains: [(MaterialSearch.Origin, Listing.Row)] = listing.chains.map { name, row in (.chain(name), row) }
        let pictures = file.deletingPathExtension()
        return Dictionary(uniqueKeysWithValues: presets + chains).mapValues { row in Self(appearance: row.appearance, picture: pictures.appending(component: row.picture), extent: row.extent) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MEASURING]

extension MaterialLibrary {
    private static let measuredSides = (shorter: 2 * Int(imaging_appearance_echo_side), longer: 6 * Int(imaging_appearance_echo_side))

    @concurrent public func appearance(of source: ImageSource, spanning width: Float = 0) async throws(RenderingError) -> MaterialAppearance {
        try await appearance(of: source.decode(longestSide: Self.measuredSides.longer), spanning: width)
    }

    @concurrent public func appearance(of image: CGImage, spanning width: Float = 0) async throws(RenderingError) -> MaterialAppearance {
        let (shorter, longer) = (min(image.width, image.height), max(image.width, image.height))
        let side = min(longer, Self.measuredSides.longer, max(1, longer * Self.measuredSides.shorter / shorter))
        let (fitted, columns, rows) = try CIImage(cgImage: image).fitted(longestSide: side)
        let pixels = try await imaging.ciContext.floatPixels(of: fitted, in: fitted.extent, colorSpace: PixelColorSpace.extendedLinearSRGB.cgColorSpace, alphaMode: .unpremultiplied)
        return try measured(pixels, columns: columns, rows: rows, spanning: width)
    }

    private func measured(_ pixels: [SIMD4<Float>], columns: Int, rows: Int, spanning width: Float) throws(RenderingError) -> MaterialAppearance {
        var record = imaging_appearance_measurement()
        try unsafe runtime.settled { error in unsafe runtime.appearance_measure(pixels, UInt32(columns), UInt32(rows), width, &record, error) }
        return MaterialAppearance(record: record)
    }

    public func difference(from one: MaterialAppearance, to other: MaterialAppearance, by comparison: imaging_appearance_comparison) -> imaging_appearance_difference {
        withUnsafePointer(to: one.record) { one in withUnsafePointer(to: other.record) { other in unsafe runtime.appearance_compare(one, other, comparison) } }
    }
}

extension MaterialAppearance {
    public init(colors swatches: [ImagePalette.Swatch]) {
        let held = swatches.sorted { one, other in one.weight > other.weight }.prefix(Int(imaging_appearance_most_colors))
        let whole = max(held.reduce(0) { sum, swatch in sum + swatch.weight }, .leastNormalMagnitude)
        let rows = held.map { swatch in imaging_appearance_color(lab: shading_rgb_to_oklab(packed_float3(swatch.linearRGB)), share: swatch.weight / whole) }
        var record = imaging_appearance_measurement()
        record.finest = 1
        record.color_count = UInt32(rows.count)
        withUnsafeMutableBytes(of: &record.colors) { colors in rows.withUnsafeBytes { bytes in unsafe colors.copyMemory(from: bytes) } }
        self.record = record
    }
}

extension material_likeness {
    public init(_ appearance: MaterialAppearance, color: Float = 1, texture: Float = 2, stops: Float = 1, tint: Float = 0.15, unmatched: Float? = nil, isUpright: Bool = false) {
        let isOneColor = appearance.record.color_count == 1 && appearance.record.octave_count == 0
        self.init(
            picture: appearance.record, comparison: imaging_appearance_comparison(stops: stops, tint: tint, unmatched: unmatched ?? (isOneColor ? 0.5 : 0), turning: isUpright ? 0 : 1), color: color,
            texture: texture)
    }
}
