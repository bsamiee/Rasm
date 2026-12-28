internal import Algorithms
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
    internal let table: ColorTable

    public init(
        size: Int, samples: [SIMD3<Float>], minimum: SIMD3<Float> = .zero, maximum: SIMD3<Float> = .one, interpolation: imaging_lut_interpolation = .imaging_lut_interpolation_tetrahedral
    ) throws(RenderingError) {
        let isCube = size > 0 && samples.count / size / size == size && samples.count.isMultiple(of: size * size)
        let colors: [SIMD3<Float>] = samples + [minimum, maximum]
        try RenderingError.require(isCube && colors.allSatisfy(\.isFinite) && all(minimum .< maximum), .parameters)
        (self.size, self.minimum, self.maximum, self.interpolation) = (size, minimum, maximum, interpolation)
        table = ColorTable(width: size * size, texels: samples.map { sample in SIMD4(sample, 1) })
    }

    // --- [FILES]

    public init(contentsOf url: URL, interpolation: imaging_lut_interpolation = .imaging_lut_interpolation_tetrahedral) throws(RenderingError) {
        let contents = try RenderingError.bridging(as: { _ in .unreadable(url, as: "a color table") }, { try String(contentsOf: url, encoding: .utf8) })
        let rows = contents.split(whereSeparator: \.isNewline).map { line in line.prefix { letter in letter != "#" }.split(whereSeparator: \.isWhitespace) }.filter { row in !row.isEmpty }
        let (colors, stated) = rows.partitioned { row in row[0].first?.isLetter == true }
        let header = Dictionary(grouping: stated) { row in Keyword(rawValue: String(row[0])) }.mapValues { rows in rows[0].dropFirst().compactMap { number in Float(number) } }
        let samples = colors.compactMap { row in Self.color(row.compactMap { number in Float(number) }) }
        func bound(_ keyword: Keyword, _ end: Int, else standard: SIMD3<Float>) -> SIMD3<Float>? {
            let numbers = header[keyword] ?? header[.range].map { range in range.dropFirst(end).prefix(1).flatMap { value in [value, value, value] } }
            return numbers.map(Self.color) ?? standard
        }
        switch (header[nil], header[.size]?.first.flatMap { Int(exactly: $0) }, bound(.minimum, 0, else: .zero), bound(.maximum, 1, else: .one)) {
        case (nil, let size?, let minimum?, let maximum?) where samples.count == colors.count:
            try self.init(size: size, samples: samples, minimum: minimum, maximum: maximum, interpolation: interpolation)
        default: throw .unreadable(url, as: "a color table")
        }
    }

    private static func color(_ numbers: [Float]) -> SIMD3<Float>? { numbers.count == 3 ? SIMD3(numbers[0], numbers[1], numbers[2]) : nil }
}
