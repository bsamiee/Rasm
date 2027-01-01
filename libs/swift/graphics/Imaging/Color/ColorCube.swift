internal import Algorithms
internal import Encoding
internal import Files
public import Foundation
public import ImagingLayout
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct ColorCube: Equatable, Sendable {
    private enum Keyword: String {
        case title = "TITLE"
        case size = "LUT_3D_SIZE"
        case minimum = "DOMAIN_MIN"
        case maximum = "DOMAIN_MAX"
        case range = "LUT_3D_INPUT_RANGE"
    }

    public let size: Int
    public let minimum: SIMD3<Float>
    public let maximum: SIMD3<Float>
    public let interpolation: imaging_lut_interpolation
    public let table: ColorTable

    public init(size: Int, samples: [SIMD3<Float>], minimum: SIMD3<Float> = .zero, maximum: SIMD3<Float> = .one, interpolation: imaging_lut_interpolation = .tetrahedral) throws(RenderingError) {
        try self.init(size: size, rows: samples, minimum: minimum, maximum: maximum, interpolation: interpolation) { $0 }
    }

    private init<Row>(
        size: Int, rows: [Row], minimum: SIMD3<Float>, maximum: SIMD3<Float>, interpolation: imaging_lut_interpolation, sample: (Row) throws(RenderingError) -> SIMD3<Float>
    ) throws(RenderingError) {
        try RenderingError.require(Self.fits(size: size, count: rows.count) && rows.count <= ColorTable.capacity && Self.isDomain(minimum, maximum), .parameters)
        (self.size, self.minimum, self.maximum, self.interpolation) = (size, minimum, maximum, interpolation)
        let texels = try rows.map { row throws(RenderingError) in
            let value = try sample(row)
            try RenderingError.require(value.isFinite, .parameters)
            return SIMD4(value, 1)
        }
        table = ColorTable(width: size * size, texels: texels)
    }

    public init(contentsOf url: URL, interpolation: imaging_lut_interpolation = .tetrahedral) throws(RenderingError) {
        var unreadable: RenderingError { .unreadable(url, as: "a color table") }
        let contents = try CollectionOfOne(url).withSecurityScope { () throws(RenderingError) -> String in
            try RenderingError.catching(try String(contentsOf: url, encoding: .utf8), as: { (_: any Error) in unreadable })
        }
        let lines = contents.lazy.split(whereSeparator: \.isNewline)
        let rows = lines.lazy.compactMap { (line: Substring) -> Substring? in
            let content = line.prefix { $0 != "#" }
            let row = content.drop(while: \.isWhitespace)
            return row.isEmpty ? nil : row
        }
        let (colors, stated) = rows.partitioned { $0.first?.isLetter == true }
        let fields = stated.map { $0.split(whereSeparator: \.isWhitespace) }
        let header = Dictionary(grouping: fields) { Keyword(rawValue: String($0[0])) }
        try RenderingError.require(header[nil] == nil && header.allSatisfy { key, lines in key == .title || lines.count == 1 }, unreadable)
        func arguments(_ key: Keyword) -> ArraySlice<Substring>? { header[key]?.first?.dropFirst() }
        func number(_ word: Substring) throws(RenderingError) -> Float {
            switch Float(word) {
            case let value? where value.isFinite: value
            default: throw unreadable
            }
        }
        func color(_ words: some Sequence<Substring>) throws(RenderingError) -> SIMD3<Float> {
            var input = words.makeIterator()
            return switch (input.next(), input.next(), input.next(), input.next()) {
            case (let red?, let green?, let blue?, nil): try SIMD3(number(red), number(green), number(blue))
            default: throw unreadable
            }
        }
        let sizes = try RenderingError.require(arguments(.size), or: unreadable)
        try RenderingError.require(sizes.count == 1, unreadable)
        let size = try RenderingError.require(sizes.first.flatMap { Int($0) }, or: unreadable)
        let range = try arguments(.range)?.map(number)
        let bounds: (SIMD3<Float>, SIMD3<Float>) =
            switch (range, arguments(.minimum), arguments(.maximum)) {
            case (nil, let lower, let upper): (try lower.map(color) ?? .zero, try upper.map(color) ?? .one)
            case (let range?, nil, nil) where range.count == 2: (SIMD3(repeating: range[0]), SIMD3(repeating: range[1]))
            default: throw unreadable
            }
        try self.init(size: size, rows: colors, minimum: bounds.0, maximum: bounds.1, interpolation: interpolation) { row throws(RenderingError) in
            try color(row.lazy.split(whereSeparator: \.isWhitespace))
        }
    }

    static func isDomain(_ minimum: SIMD3<Float>, _ maximum: SIMD3<Float>) -> Bool { minimum.isFinite && maximum.isFinite && all(minimum .< maximum) }

    static func fits(size: Int, count: Int) -> Bool { size > 0 && count / size / size == size && count.isMultiple(of: size * size) }
}
