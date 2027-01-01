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

        fileprivate var hasFiniteGeometry: Bool {
            func finite(_ vector: SIMD2<Double>) -> Bool { Float(vector.x).isFinite && Float(vector.y).isFinite }
            return finite(position) && (handles.map { controls in finite(controls.leading) && finite(controls.top) && finite(controls.trailing) && finite(controls.bottom) } ?? true)
        }

        public func translated(by delta: SIMD2<Double>) -> Self {
            let moved = handles.map { controls in Handles(leading: controls.leading + delta, top: controls.top + delta, trailing: controls.trailing + delta, bottom: controls.bottom + delta) }
            let point = Self(position: position + delta, color: color, handles: moved)
            return point.hasFiniteGeometry ? point : self
        }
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
        let hasHandles = points.first?.handles != nil
        switch columns {
        case 2... where points.count.isMultiple(of: columns) && points.count / columns >= 2 && points.allSatisfy({ point in (point.handles != nil) == hasHandles && point.hasFiniteGeometry }):
            self.columns = columns
            self.points = points
            self.background = background
            self.smoothsColors = smoothsColors
            self.interpolation = interpolation
        default: return nil
        }
    }

    public init?<Failure: Error>(columns: Int, rows: Int, color: (SIMD2<Double>) throws(Failure) -> PerceptualColor) throws(Failure) {
        switch (columns, rows) {
        case (2..., 2...) where rows <= Int.max / MemoryLayout<Point>.stride / columns:
            let extent = SIMD2(Double(columns - 1), Double(rows - 1))
            let points = try product(0..<rows, 0..<columns).map { row, column throws(Failure) in
                let position = SIMD2(Double(column), Double(row)) / extent
                return try Point(position: position, color: color(position))
            }
            self.init(columns: columns, points: points)
        default: return nil
        }
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let mesh = try Self(
            columns: values.decode(Int.self, forKey: .columns), points: values.decode([Point].self, forKey: .points), background: values.decode(PerceptualColor.self, forKey: .background),
            smoothsColors: values.decode(Bool.self, forKey: .smoothsColors), interpolation: values.decode(Interpolation.self, forKey: .interpolation))
        self = try DecodingError.require(
            mesh,
            or: .dataCorruptedError(
                forKey: .points, in: values, debugDescription: "A mesh needs at least two complete rows and columns, finite Float coordinates and handles on every point or on none."))
    }

    public var rows: Int { points.count / columns }
    public var headroom: Double? { PerceptualColor.peak(background.headroom, points.lazy.compactMap(\.color.headroom).max()) }

    public func mapPoints<Failure: Error>(_ transform: (Point) throws(Failure) -> Point) throws(Failure) -> Self? {
        try Self(columns: columns, points: points.map(transform), background: background, smoothsColors: smoothsColors, interpolation: interpolation)
    }

    public subscript(index: Int) -> Point {
        get { points[index] }
        set {
            let previous = points[index]
            let point = Point(position: newValue.position, color: newValue.color, handles: previous.handles.map { handles in newValue.handles ?? handles })
            points[index] = point.hasFiniteGeometry ? point : Point(position: previous.position, color: newValue.color, handles: previous.handles)
        }
    }
}
