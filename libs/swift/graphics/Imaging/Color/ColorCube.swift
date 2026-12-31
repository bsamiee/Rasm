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
    let table: ColorTable

    public init(size: Int, samples: [SIMD3<Float>], minimum: SIMD3<Float> = .zero, maximum: SIMD3<Float> = .one, interpolation: imaging_lut_interpolation = .tetrahedral) throws(RenderingError) {
        let isCube = size > 0 && samples.count / size / size == size && samples.count.isMultiple(of: size * size)
        try RenderingError.require(isCube && samples.allSatisfy(\.isFinite) && Self.isDomain(minimum, maximum), .parameters)
        (self.size, self.minimum, self.maximum, self.interpolation) = (size, minimum, maximum, interpolation)
        table = ColorTable(width: size * size, texels: samples.map { sample in SIMD4(sample, 1) })
    }

    // --- [FILES]

    public init(contentsOf url: URL, interpolation: imaging_lut_interpolation = .tetrahedral) throws(RenderingError) {
        let contents = try RenderingError.bridging(as: { _ in .unreadable(url, as: "a color table") }, { try String(contentsOf: url, encoding: .utf8) })
        let rows = contents.split(whereSeparator: \.isNewline).map { line in line.prefix { letter in letter != "#" }.split(whereSeparator: \.isWhitespace) }.filter { row in !row.isEmpty }
        func numbers(_ words: some Collection<Substring>) -> [Float]? {
            let numbers = words.compactMap { word in Float(word) }.filter(\.isFinite)
            return numbers.count == words.count ? numbers : nil
        }
        let (colors, stated) = rows.partitioned { row in row[0].first?.isLetter == true }
        let header = Dictionary(grouping: stated) { row in Keyword(rawValue: String(row[0])) }
        let values = header.filter { keyword, _ in keyword != .title }.compactMapValues { rows in rows.count == 1 ? numbers(rows[0].dropFirst()) : nil }
        let isNumeric = values.count == header.keys.count { keyword in keyword != .title }
        let isSingle = header[.range] == nil || header[.minimum] == nil && header[.maximum] == nil
        let isStated = header[nil] == nil && isNumeric && isSingle
        let range = values[.range].map { ends in ends.count == 2 ? ends : [] }
        func bound(_ keyword: Keyword, _ end: Int, else standard: SIMD3<Float>) -> SIMD3<Float>? {
            switch (values[keyword], range) {
            case (let color?, _): Self.color(color)
            case (nil, let ends?): ends.isEmpty ? nil : SIMD3(repeating: ends[end])
            case (nil, nil): standard
            }
        }
        let samples = colors.compactMap { row in numbers(row).flatMap(Self.color) }
        let size = values[.size].flatMap { size in size.count == 1 ? Int(exactly: size[0]) : nil }
        switch (size, bound(.minimum, 0, else: .zero), bound(.maximum, 1, else: .one)) {
        case (let size?, let minimum?, let maximum?) where isStated && samples.count == colors.count:
            try self.init(size: size, samples: samples, minimum: minimum, maximum: maximum, interpolation: interpolation)
        default: throw .unreadable(url, as: "a color table")
        }
    }

    static func isDomain(_ minimum: SIMD3<Float>, _ maximum: SIMD3<Float>) -> Bool { minimum.isFinite && maximum.isFinite && all(minimum .< maximum) }

    private static func color(_ numbers: [Float]) -> SIMD3<Float>? { numbers.count == 3 ? SIMD3(numbers[0], numbers[1], numbers[2]) : nil }
}
