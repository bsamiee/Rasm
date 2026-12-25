internal import Algorithms
internal import Encoding
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public struct ColorMesh: Codable, Hashable, Sendable {
    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Point: Codable, Hashable, Sendable {
        @MemberwiseInit(.public) public struct Handles: Codable, Hashable, Sendable {
            public var leading: SIMD2<Double>
            public var top: SIMD2<Double>
            public var trailing: SIMD2<Double>
            public var bottom: SIMD2<Double>
        }

        public var position: SIMD2<Double>
        public var color: PerceptualColor
        public var handles: Handles?
    }

    public enum Interpolation: String, CaseIterable, Codable, Hashable, Sendable {
        case device
        case perceptual
    }

    public let columns: Int
    public private(set) var points: [Point]
    public var background: PerceptualColor
    public var smoothsColors: Bool
    public var interpolation: Interpolation

    public init?(columns: Int, points: [Point], background: PerceptualColor = .clear, smoothsColors: Bool = true, interpolation: Interpolation = .device) {
        switch columns {
        case 2... where points.count.isMultiple(of: columns) && points.count / columns >= 2 && Set(points.map { point in point.handles == nil }).count == 1:
            self.columns = columns
            self.points = points
            self.background = background
            self.smoothsColors = smoothsColors
            self.interpolation = interpolation
        default: return nil
        }
    }

    public init?(columns: Int, rows: Int, color: (SIMD2<Double>) -> PerceptualColor) {
        let positions = product(0..<max(rows, 0), 0..<max(columns, 0)).map { row, column in SIMD2(Double(column) / Double(columns - 1), Double(row) / Double(rows - 1)) }
        self.init(columns: columns, points: positions.map { position in Point(position: position, color: color(position)) })
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let mesh = try Self(
            columns: values.decode(Int.self, forKey: .columns), points: values.decode([Point].self, forKey: .points), background: values.decode(PerceptualColor.self, forKey: .background),
            smoothsColors: values.decode(Bool.self, forKey: .smoothsColors), interpolation: values.decode(Interpolation.self, forKey: .interpolation))
        self =
            switch mesh {
            case let mesh?: mesh
            case nil: throw DecodingError.dataCorruptedError(forKey: .points, in: values, debugDescription: "A mesh takes full rows of 2 or more points, with handles on every point or on none.")
            }
    }

    public var rows: Int { points.count / columns }

    public subscript(index: Int) -> Point {
        get { points[index] }
        set { points[index] = Point(position: newValue.position, color: newValue.color, handles: points[index].handles.map { handles in newValue.handles ?? handles }) }
    }
}
