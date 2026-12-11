internal import Algorithms
public import CoreGraphics
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public enum GradientInterpolationSpace: Codable, Hashable, Sendable {
    case oklch(HueInterpolation)
    case oklab
    case displayP3Linear
    case sRGBLinear

    public static let oklchShorter: Self = .oklch(.shorter)
}

public enum GradientGeometry: Codable, Hashable, Sendable {
    case linear(angleDegrees: Double)
    case radial(center: CGPoint, startRadiusRatio: Double, endRadiusRatio: Double)
    case angular(center: CGPoint, angleDegrees: Double)
    case mesh(MeshGrid)
}

// --- [MODELS] --------------------------------------------------------------------------

public struct MeshStop: Codable, Hashable, Sendable {
    public let position: SIMD2<Double>
    public let color: PerceptualColor

    public init(position: SIMD2<Double>, color: PerceptualColor) {
        self.position = SIMD2(
            position.x.isFinite ? min(max(position.x, 0.0), 1.0) : 0.0,
            position.y.isFinite ? min(max(position.y, 0.0), 1.0) : 0.0,
        )
        self.color = color
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            position: values.decode(SIMD2<Double>.self, forKey: .position),
            color: values.decode(PerceptualColor.self, forKey: .color),
        )
    }
}

public struct MeshGrid: Codable, Hashable, Sendable {
    public let rows: Int
    public let columns: Int
    public let points: [MeshStop]

    public init?(rows: Int, columns: Int, points: [MeshStop]) {
        let (count, overflow) = rows.multipliedReportingOverflow(by: columns)
        guard rows >= 2, columns >= 2, !overflow, points.count == count else { return nil }
        self.rows = rows
        self.columns = columns
        self.points = points
    }

    public static func uniform(rows: Int, columns: Int, color: PerceptualColor) -> Self? {
        guard rows >= 2, columns >= 2, !rows.multipliedReportingOverflow(by: columns).overflow else { return nil }
        let points = product(0..<rows, 0..<columns).map { row, column in
            MeshStop(
                position: SIMD2(Double(column) / Double(columns - 1), Double(row) / Double(rows - 1)),
                color: color,
            )
        }
        return Self(rows: rows, columns: columns, points: points)
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let rows = try values.decode(Int.self, forKey: .rows)
        let columns = try values.decode(Int.self, forKey: .columns)
        let points = try values.decode([MeshStop].self, forKey: .points)
        guard let grid = Self(rows: rows, columns: columns, points: points) else {
            throw DecodingError.dataCorruptedError(forKey: .points, in: values, debugDescription: "Mesh requires at least two rows and columns and one point per grid position.")
        }
        self = grid
    }
}

public struct ColorGradient: Codable, Hashable, Sendable {
    // --- [STOP]

    public struct Stop: Identifiable, Codable, Hashable, Sendable {
        public let id: UUID
        public let color: PerceptualColor
        public let location: Double

        public init(color: PerceptualColor, location: Double, id: UUID = UUID()) {
            self.id = id
            self.color = color
            self.location = Self.normalizedLocation(location)
        }

        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            try self.init(
                color: values.decode(PerceptualColor.self, forKey: .color),
                location: values.decode(Double.self, forKey: .location),
                id: values.decode(UUID.self, forKey: .id),
            )
        }

        public func withColor(_ color: PerceptualColor) -> Self {
            Self(color: color, location: location, id: id)
        }

        public func withLocation(_ location: Double) -> Self {
            Self(color: color, location: location, id: id)
        }

        public static func normalizedLocation(_ location: Double) -> Double {
            location.isFinite ? min(max(location, 0.0), 1.0) : 0.0
        }
    }

    // --- [VALUES]

    public private(set) var stops: [Stop]
    public var geometry: GradientGeometry
    public var interpolation: GradientInterpolationSpace

    public init(
        stops: [Stop] = [],
        geometry: GradientGeometry = .linear(angleDegrees: 90.0),
        interpolation: GradientInterpolationSpace = .oklch(.shorter),
    ) {
        self.stops = stops.uniqued(on: \.id).sorted { lhs, rhs in lhs.location < rhs.location }
        self.geometry = geometry
        self.interpolation = interpolation
    }

    public init(
        stops: [Stop],
        angleDegrees: Double,
        interpolation: GradientInterpolationSpace = .oklch(.shorter),
    ) {
        self.init(
            stops: stops,
            geometry: .linear(angleDegrees: Self.normalizedAngle(angleDegrees)),
            interpolation: interpolation,
        )
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            stops: try values.decode([Stop].self, forKey: .stops),
            geometry: try values.decodeIfPresent(GradientGeometry.self, forKey: .geometry) ?? .linear(angleDegrees: 90.0),
            interpolation: try values.decodeIfPresent(GradientInterpolationSpace.self, forKey: .interpolation) ?? .oklch(.shorter),
        )
    }

    public subscript(id id: Stop.ID) -> Stop? {
        get { stops.first { stop in stop.id == id } }
        set {
            let remaining = stops.filter { stop in stop.id != id }
            stops =
                newValue.map { value in
                    let updated = value.id == id ? value : Stop(color: value.color, location: value.location, id: id)
                    let insertion = remaining.partitioningIndex { neighbor in neighbor.location > updated.location }
                    return Array(remaining[..<insertion]) + [updated] + Array(remaining[insertion...])
                } ?? remaining
        }
    }

    // --- [SAMPLING]

    public func color(at location: Double) -> PerceptualColor? {
        guard let first = stops.first, let last = stops.last else { return nil }
        let t = Stop.normalizedLocation(location)
        if t <= first.location { return first.color }
        if t >= last.location { return last.color }
        let segmentIndex = stops.partitioningIndex { stop in stop.location > t }
        let lhs = stops[segmentIndex - 1]
        let rhs = stops[segmentIndex]
        let span = rhs.location - lhs.location
        let localRatio = span > 0 ? (t - lhs.location) / span : 0.0
        return interpolate(lhs.color, rhs.color, ratio: localRatio)
    }

    public func approximateAverageColor(ignoreAlpha: Bool = false) -> PerceptualColor? {
        guard let first = stops.first, let last = stops.last else { return nil }
        guard stops.count > 1 else {
            return ignoreAlpha ? first.color.withAlpha(1.0) : first.color
        }
        let prefixSpan = first.location
        let suffixSpan = 1.0 - last.location
        let inner = stops.adjacentPairs().reduce((xyz: first.color.xyz * prefixSpan, alpha: first.color.alpha * prefixSpan)) { acc, pair in
            let span = pair.1.location - pair.0.location
            guard span > 0 else { return acc }
            let midpoint = interpolate(pair.0.color, pair.1.color, ratio: 0.5)
            return (acc.xyz + midpoint.xyz * span, acc.alpha + midpoint.alpha * span)
        }
        let totalXYZ = inner.xyz + last.color.xyz * suffixSpan
        let totalAlpha = ignoreAlpha ? 1.0 : min(max(inner.alpha + last.color.alpha * suffixSpan, 0.0), 1.0)
        return PerceptualColor(xyz: totalXYZ, alpha: totalAlpha)
    }

    public func cgGradient(in colorSpace: CGColorSpace? = nil, subdivisionsPerSegment: Int = 8) -> CGGradient? {
        guard let first = stops.first else { return nil }
        guard let space = colorSpace ?? extendedLinearDisplayP3Space else { return nil }
        let samples: [(color: PerceptualColor, location: Double)] =
            stops.count == 1
            ? [(first.color, 0.0), (first.color, 1.0)]
            : sampledColors(subdivisionsPerSegment: subdivisionsPerSegment)
        let cgColors = samples.map(\.color.cgColor) as CFArray
        let locations = samples.map { sample in CGFloat(sample.location) }
        return unsafe CGGradient(colorsSpace: space, colors: cgColors, locations: locations)
    }

    public func sampledColors(subdivisionsPerSegment: Int = 8) -> [(color: PerceptualColor, location: Double)] {
        guard let last = stops.last else { return [] }
        guard stops.count > 1 else { return [(last.color, last.location)] }
        let count = max(1, subdivisionsPerSegment)
        let body = stops.adjacentPairs().flatMap { pair in
            let span = pair.1.location - pair.0.location
            return (0..<count).map { step in
                let fraction = Double(step) / Double(count)
                return (color: interpolate(pair.0.color, pair.1.color, ratio: fraction), location: pair.0.location + span * fraction)
            }
        }
        return body + [(last.color, last.location)]
    }

    // --- [INTERNALS]

    private func interpolate(_ lhs: PerceptualColor, _ rhs: PerceptualColor, ratio: Double) -> PerceptualColor {
        switch interpolation {
            case .oklch(let hueMode):
                lhs.mixed(with: rhs, ratio: ratio, in: .oklch, hue: hueMode, premultiplied: true)
            case .oklab:
                lhs.mixed(with: rhs, ratio: ratio, in: .oklab, premultiplied: true)
            case .displayP3Linear:
                lhs.mixed(with: rhs, ratio: ratio, in: .displayP3Linear, premultiplied: true)
            case .sRGBLinear:
                lhs.mixed(with: rhs, ratio: ratio, in: .sRGBLinear, premultiplied: true)
        }
    }

    private static func normalizedAngle(_ angle: Double) -> Double {
        guard angle.isFinite else { return 90.0 }
        let turn = angle.truncatingRemainder(dividingBy: 360.0)
        return turn < 0 ? turn + 360.0 : turn
    }
}
