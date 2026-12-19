internal import Algorithms
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public enum MeshColorSpace: String, Codable, Hashable, Sendable {
    case device
    case perceptual
}

// --- [MODELS] --------------------------------------------------------------------------

public struct MeshStop: Codable, Hashable, Sendable {
    public struct Handles: Codable, Hashable, Sendable {
        public let leading: SIMD2<Double>
        public let top: SIMD2<Double>
        public let trailing: SIMD2<Double>
        public let bottom: SIMD2<Double>

        public init(leading: SIMD2<Double>, top: SIMD2<Double>, trailing: SIMD2<Double>, bottom: SIMD2<Double>) {
            self.leading = leading
            self.top = top
            self.trailing = trailing
            self.bottom = bottom
        }
    }

    public let position: SIMD2<Double>
    public let color: PerceptualColor
    public let handles: Handles?

    public init(position: SIMD2<Double>, color: PerceptualColor, handles: Handles? = nil) {
        self.position = SIMD2(position.x.isFinite ? position.x : 0, position.y.isFinite ? position.y : 0).clamped(lowerBound: .zero, upperBound: .one)
        self.color = color
        self.handles = handles
    }

    public init(from decoder: any Decoder) throws(DecodingError) {
        self = try DecodingError.converting(at: decoder.codingPath) {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            return try Self(
                position: values.decode(SIMD2<Double>.self, forKey: .position), color: values.decode(PerceptualColor.self, forKey: .color),
                handles: values.decodeIfPresent(Handles.self, forKey: .handles))
        }
    }

    public func withColor(_ color: PerceptualColor) -> Self { Self(position: position, color: color, handles: handles) }
}

public struct MeshGrid: Codable, Hashable, Sendable {
    public let rows: Int
    public let columns: Int
    public let points: [MeshStop]
    public let background: PerceptualColor
    public let smoothsColors: Bool
    public let colorSpace: MeshColorSpace

    public init?(rows: Int, columns: Int, points: [MeshStop], background: PerceptualColor = .clear, smoothsColors: Bool = true, colorSpace: MeshColorSpace = .device) {
        let (count, overflow) = rows.multipliedReportingOverflow(by: columns)
        let explicitHandles = points.first?.handles != nil
        let handlesAreValid = points.allSatisfy { point in
            switch point.handles {
            case let handles?: explicitHandles && [handles.leading, handles.top, handles.trailing, handles.bottom].allSatisfy { Float($0.x).isFinite && Float($0.y).isFinite }
            case nil: !explicitHandles
            }
        }
        switch (rows, columns) {
        case (2..., 2...) where !overflow && points.count == count && handlesAreValid:
            self.rows = rows
            self.columns = columns
            self.points = points
            self.background = background
            self.smoothsColors = smoothsColors
            self.colorSpace = colorSpace
        default: return nil
        }
    }

    public func withPoints(_ points: [MeshStop]) -> Self? { Self(rows: rows, columns: columns, points: points, background: background, smoothsColors: smoothsColors, colorSpace: colorSpace) }

    public static func uniform(rows: Int, columns: Int, color: PerceptualColor) -> Self? {
        switch (rows, columns) {
        case (2..., 2...) where !rows.multipliedReportingOverflow(by: columns).overflow:
            let points = product(0..<rows, 0..<columns).map { row, column in MeshStop(position: SIMD2(Double(column) / Double(columns - 1), Double(row) / Double(rows - 1)), color: color) }
            return Self(rows: rows, columns: columns, points: points)
        default: return nil
        }
    }

    public init(from decoder: any Decoder) throws(DecodingError) {
        self = try DecodingError.converting(at: decoder.codingPath) {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let rows = try values.decode(Int.self, forKey: .rows)
            let columns = try values.decode(Int.self, forKey: .columns)
            let points = try values.decode([MeshStop].self, forKey: .points)
            let background = try values.decodeIfPresent(PerceptualColor.self, forKey: .background) ?? .clear
            let smoothsColors = try values.decodeIfPresent(Bool.self, forKey: .smoothsColors) ?? true
            let colorSpace = try values.decodeIfPresent(MeshColorSpace.self, forKey: .colorSpace) ?? .device
            return switch Self(rows: rows, columns: columns, points: points, background: background, smoothsColors: smoothsColors, colorSpace: colorSpace) {
            case let grid?: grid
            case nil:
                throw DecodingError.dataCorruptedError(
                    forKey: .points, in: values, debugDescription: "Mesh requires one point per grid position and finite handles supplied for every point or omitted throughout.")
            }
        }
    }
}
