internal import Algorithms
internal import Concurrency
public import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import Encoding
internal import Files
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

    public var colors: [imaging_appearance_color] { unsafe RecordLayout.read(record.colors, count: Int(record.color_count), as: imaging_appearance_color.self) }
    public var octaves: [imaging_appearance_octave] { unsafe RecordLayout.read(record.octaves, count: Int(record.octave_count), as: imaging_appearance_octave.self) }
}

extension MaterialAppearance {
    public init(colors swatches: [ImagePalette.Swatch]) {
        let held = swatches.min(count: Int(imaging_appearance_most_colors)) { one, other in one.weight > other.weight }
        let whole = max(held.reduce(0) { sum, swatch in sum + Double(swatch.weight) }, .leastNormalMagnitude)
        let rows = held.map { swatch in imaging_appearance_color(lab: shading_rgb_to_oklab(packed_float3(swatch.linearRGB)), share: Float(Double(swatch.weight) / whole)) }
        var record = imaging_appearance_measurement()
        record.finest = 1
        record.color_count = UInt32(rows.count)
        withUnsafeMutableBytes(of: &record.colors) { colors in rows.withUnsafeBytes { bytes in unsafe colors.copyMemory(from: bytes) } }
        self.record = record
    }
}

extension MaterialAppearance: Codable {
    private enum CodingKeys: CodingKey { case colors, octaves, finest, width }

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        func filled<Row, Rows: BitwiseCopyable>(_ rows: inout Rows, by key: CodingKeys, holding _: Row.Type) throws(any Error) -> UInt32 {
            var numbers = try fields.nestedUnkeyedContainer(forKey: key)
            let limit = MemoryLayout<Rows>.size / MemoryLayout<Float>.stride
            let width = MemoryLayout<Row>.stride / MemoryLayout<Float>.stride
            let lanes = try (0..<min(limit, numbers.count ?? limit)).compactMap { _ in try numbers.isAtEnd ? nil : numbers.decode(Float.self) }
            try RenderingError.require(numbers.isAtEnd && lanes.count.isMultiple(of: width), .malformed, at: key.stringValue, stating: "Expected whole rows of at most \(limit) numbers")
            return try unsafe RecordLayout.copying(lanes.span, into: &rows) / UInt32(width)
        }
        var record = imaging_appearance_measurement()
        let counts = try (filled(&record.colors, by: .colors, holding: imaging_appearance_color.self), filled(&record.octaves, by: .octaves, holding: imaging_appearance_octave.self))
        (record.color_count, record.octave_count) = counts
        (record.finest, record.width) = try (fields.decode(Float.self, forKey: .finest), fields.decode(Float.self, forKey: .width))
        self.record = record
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        func lanes<Row, Rows: BitwiseCopyable>(of rows: borrowing Rows, _ count: UInt32, holding _: Row.Type) -> [Float] {
            unsafe RecordLayout.read(rows, count: Int(count) * MemoryLayout<Row>.stride / MemoryLayout<Float>.stride, as: Float.self)
        }
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(lanes(of: record.colors, record.color_count, holding: imaging_appearance_color.self), forKey: .colors)
        try fields.encode(lanes(of: record.octaves, record.octave_count, holding: imaging_appearance_octave.self), forKey: .octaves)
        try fields.encode(record.finest, forKey: .finest)
        try fields.encode(record.width, forKey: .width)
    }
}

@MemberwiseInit(.public) public struct MaterialLook: Equatable, Sendable {
    public let appearance: MaterialAppearance
    public var picture: URL? = nil
    public var extent: SIMD2<Float> = .zero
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

    static func listed(at file: URL) throws(RenderingError) -> [(MaterialSearch.Origin, Self)] {
        try RenderingError.checkCancellation()
        let listing = try [file].withSecurityScope { () throws(RenderingError) in
            let data = try RenderingError.bridging(as: { error in .libraryNotFound(file, error) }) { try Data(contentsOf: file, options: .mappedIfSafe) }
            return try RenderingError.bridging(as: { error in .refused(.init(.malformed, at: file.path(percentEncoded: false), stating: "\(error)")) }) {
                try JSONDecoder().decode(Listing.self, from: data)
            }
        }
        try RenderingError.checkCancellation()
        let pictures = file.deletingPathExtension()
        func look(_ row: Listing.Row) -> Self { Self(appearance: row.appearance, picture: pictures.appending(component: row.picture), extent: row.extent) }
        let presets = listing.stages.lazy.flatMap { stage, rows in rows.lazy.map { name, row in (MaterialSearch.Origin.look(stage: stage, preset: name), look(row)) } }
        return Array(chain(presets, listing.chains.lazy.map { name, row in (MaterialSearch.Origin.chain(name), look(row)) }))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MaterialLibrary {
    private static let measuredSides = (shorter: 2 * Int(imaging_appearance_echo_side), longer: 6 * Int(imaging_appearance_echo_side))

    private static func measuredSide(_ width: Int, _ height: Int) -> Int {
        let (shorter, longer) = (min(width, height), max(width, height))
        return shorter > 0 ? min(longer, measuredSides.longer, Int(clamping: Int128(longer) * Int128(measuredSides.shorter) / Int128(shorter))) : measuredSides.longer
    }

    @concurrent public func appearance(of source: ImageSource, spanning width: Float = 0, within memory: PixelBudget = .memory) async throws(RenderingError) -> MaterialAppearance {
        let properties: ImageProperties? =
            switch source {
            case .movie: nil
            case .data, .file: try source.properties()
            }
        let side = properties.map { image in Self.measuredSide(image.pixelWidth, image.pixelHeight) } ?? Self.measuredSides.longer
        return try await appearance(of: source.decode(longestSide: side, within: memory), spanning: width, within: memory)
    }

    @concurrent public func appearance(of image: CGImage, spanning width: Float = 0, within memory: PixelBudget = .memory) async throws(RenderingError) -> MaterialAppearance {
        try RenderingError.checkCancellation()
        try RenderingError.require(none: imaging_appearance_measurement.refusals(of: width, at: \.width))
        let source = CIImage(cgImage: image)
        let side = Self.measuredSide(image.width, image.height)
        let (fitted, columns, rows) = try side < max(image.width, image.height) ? source.fitted(longestSide: side) : (source, image.width, image.height)
        let linear = PixelColorSpace.extendedLinearSRGB
        let space = try RenderingError.require(linear.cgColorSpace, or: .unavailable(.colorSpace(linear.name as String)))
        let bytes = try memory.admit(width: columns, height: rows, bytesPerPixel: MemoryLayout<SIMD4<Float>>.stride)
        let workspace = Int(imaging_appearance_workspace(UInt32(columns), UInt32(rows))) * MemoryLayout<Float>.stride
        return try await memory.holding(workspace + bytes) { () async throws(RenderingError) in
            defer { extendLifetime(self) }
            let pixels = try await ciContext.floatPixels(of: fitted, in: fitted.extent, colorSpace: space, alphaMode: .unpremultiplied, within: PixelBudget(bytes: bytes))
            try RenderingError.checkCancellation()
            var record = imaging_appearance_measurement()
            try unsafe settled { error in unsafe runtime.appearance_measure(pixels, UInt32(columns), UInt32(rows), width, &record, error) }
            try RenderingError.checkCancellation()
            return MaterialAppearance(record: record)
        }
    }

    public func difference(from one: MaterialAppearance, to other: MaterialAppearance, by comparison: imaging_appearance_comparison) -> imaging_appearance_difference {
        defer { extendLifetime(self) }
        return withUnsafePointer(to: one.record) { one in withUnsafePointer(to: other.record) { other in unsafe runtime.appearance_compare(one, other, comparison) } }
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
