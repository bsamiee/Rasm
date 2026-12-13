internal import Algorithms
public import CoreGraphics
internal import Encoding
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
        self.position = SIMD2(position.x.isFinite ? min(max(position.x, 0), 1) : 0, position.y.isFinite ? min(max(position.y, 0), 1) : 0)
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
        let handleCount = points.count { $0.handles != nil }
        let handlesAreValid = points.lazy.compactMap(\.handles).allSatisfy { handles in
            [handles.leading, handles.top, handles.trailing, handles.bottom].allSatisfy { Float($0.x).isFinite && Float($0.y).isFinite }
        }
        switch (rows, columns) {
        case (2..., 2...) where !overflow && points.count == count && (handleCount == 0 || handleCount == count) && handlesAreValid:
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

        public init(from decoder: any Decoder) throws(DecodingError) {
            self = try DecodingError.converting(at: decoder.codingPath) {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                return try Self(color: values.decode(PerceptualColor.self, forKey: .color), location: values.decode(Double.self, forKey: .location), id: values.decode(UUID.self, forKey: .id))
            }
        }

        public func withColor(_ color: PerceptualColor) -> Self { Self(color: color, location: location, id: id) }

        public func withLocation(_ location: Double) -> Self { Self(color: color, location: location, id: id) }

        public static func normalizedLocation(_ location: Double) -> Double { location.isFinite ? min(max(location, 0), 1) : 0 }
    }

    // --- [VALUES]

    public private(set) var stops: [Stop]
    public var geometry: GradientGeometry
    public var interpolation: GradientInterpolationSpace

    public init(stops: [Stop] = [], geometry: GradientGeometry = .linear(angleDegrees: 90.0), interpolation: GradientInterpolationSpace = .oklch(.shorter)) {
        self.stops = stops.uniqued(on: \.id).sorted { lhs, rhs in lhs.location < rhs.location }
        self.geometry = geometry
        self.interpolation = interpolation
    }

    public init(stops: [Stop], angleDegrees: Double, interpolation: GradientInterpolationSpace = .oklch(.shorter)) {
        self.init(stops: stops, geometry: .linear(angleDegrees: angleDegrees.isFinite ? constrainAngle(angleDegrees) : 90), interpolation: interpolation)
    }

    public init(from decoder: any Decoder) throws(DecodingError) {
        self = try DecodingError.converting(at: decoder.codingPath) {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            return Self(
                stops: try values.decode([Stop].self, forKey: .stops), geometry: try values.decodeIfPresent(GradientGeometry.self, forKey: .geometry) ?? .linear(angleDegrees: 90.0),
                interpolation: try values.decodeIfPresent(GradientInterpolationSpace.self, forKey: .interpolation) ?? .oklch(.shorter))
        }
    }

    public subscript(id id: Stop.ID) -> Stop? {
        get { stops.first { stop in stop.id == id } }
        set {
            let replacement = newValue.map { value in value.id == id ? value : Stop(color: value.color, location: value.location, id: id) }
            stops =
                switch replacement {
                case let updated? where self[id: id]?.location == updated.location: stops.map { stop in stop.id == id ? updated : stop }
                case let updated?:
                    {
                        let remaining = stops.filter { stop in stop.id != id }
                        let insertion = remaining.partitioningIndex { neighbor in neighbor.location > updated.location }
                        return Array(remaining[..<insertion]) + [updated] + Array(remaining[insertion...])
                    }()
                case nil: stops.filter { stop in stop.id != id }
                }
        }
    }

    // --- [SAMPLING]

    public func color(at location: Double) -> PerceptualColor? {
        let stops = rampStops
        let t = Stop.normalizedLocation(location)
        let index = stops.partitioningIndex { stop in stop.location > t }
        return switch index {
        case 0: stops.first?.color
        case stops.endIndex: stops.last?.color
        default:
            {
                let left = stops[index - 1]
                let right = stops[index]
                return interpolate(left.color, right.color, ratio: (t - left.location) / (right.location - left.location))
            }()
        }
    }

    public func approximateAverageColor(ignoreAlpha: Bool = false) -> PerceptualColor? {
        func sample(_ color: PerceptualColor) -> PerceptualColor { ignoreAlpha ? color.withAlpha(1) : color }

        let stops = rampStops
        return stops.first.flatMap { first in
            stops.last.map { last in
                let prefix = sample(first.color)
                let suffix = sample(last.color)
                let outer = (
                    xyz: prefix.xyz * (prefix.alpha * first.location) + suffix.xyz * (suffix.alpha * (1 - last.location)), alpha: prefix.alpha * first.location + suffix.alpha * (1 - last.location)
                )
                let coverage = stops.adjacentPairs().reduce(outer) { accumulated, pair in
                    let span = pair.1.location - pair.0.location
                    let midpoint = interpolate(sample(pair.0.color), sample(pair.1.color), ratio: 0.5)
                    let weight = midpoint.alpha * span
                    return (accumulated.xyz + midpoint.xyz * weight, accumulated.alpha + weight)
                }
                let headroom = stops.lazy.map(\.color).filter { $0.alpha > 0 || ignoreAlpha }.compactMap(\.headroom).max()
                return coverage.alpha > 0 ? PerceptualColor(xyz: coverage.xyz / coverage.alpha, alpha: coverage.alpha, headroom: headroom) : .clear
            }
        }
    }

    public func cgGradient(in colorSpace: CGColorSpace? = nil, maximumDeltaE: Double = PerceptualColor.jnd / 4) -> CGGradient? {
        let stops = rampStops
        let destination = colorSpace ?? (interpolation == .sRGBLinear ? extendedLinearSRGBSpace : extendedLinearDisplayP3Space)
        switch (stops.first, destination) {
        case (let first?, let space?):
            let isLinearRGB = space == extendedLinearSRGBSpace || space == extendedLinearDisplayP3Space
            let isUniformAlpha = stops.adjacentPairs().allSatisfy { left, right in left.color.alpha == right.color.alpha }
            let samples: [(color: PerceptualColor, location: Double)] =
                switch (stops.count, interpolation, isLinearRGB && isUniformAlpha) {
                case (1, _, _): [(first.color, 0), (first.color, 1)]
                case (_, .sRGBLinear, true), (_, .displayP3Linear, true): stops.map { ($0.color, $0.location) }
                default: quartzColors(in: space, usesWorkingSpace: isLinearRGB, maximumDeltaE: maximumDeltaE)
                }
            let cgColors = samples.map(\.color.cgColor) as CFArray
            let locations = samples.map { sample in CGFloat(sample.location) }
            return unsafe CGGradient(colorsSpace: space, colors: cgColors, locations: locations)
        case (nil, _), (_, nil): return nil
        }
    }

    public func sampledColors(maximumDeltaE: Double = PerceptualColor.jnd / 4) -> [(color: PerceptualColor, location: Double)] {
        sampledColors(maximumDeltaE: maximumDeltaE, project: \.self) { lhs, rhs, ratio in lhs.mixed(with: rhs, ratio: ratio, in: .xyzD65) }
    }

    private func quartzColors(in space: CGColorSpace, usesWorkingSpace: Bool, maximumDeltaE: Double) -> [(color: PerceptualColor, location: Double)] {
        func matching(_ color: PerceptualColor) -> CGColor? { color.cgColor.converted(to: space, intent: .relativeColorimetric, options: nil) }
        let project: (PerceptualColor) -> PerceptualColor = { color in usesWorkingSpace ? color : (matching(color).flatMap(PerceptualColor.init(cgColor:)) ?? color) }
        return sampledColors(maximumDeltaE: maximumDeltaE, project: project) { lhs, rhs, ratio in
            let straight = lhs.mixed(with: rhs, ratio: ratio, in: .xyzD65, premultiplied: false)
            let matched = usesWorkingSpace ? nil : (matching(lhs)?.components, matching(rhs)?.components)
            switch matched {
            case (let from?, let to?)? where from.count == to.count:
                let components = zip(from, to).map { start, end in start + (end - start) * CGFloat(ratio) }
                let interpolated = unsafe CGColor(colorSpace: space, components: components)
                return interpolated.flatMap(PerceptualColor.init(cgColor:)) ?? straight
            default: return straight
            }
        }
    }

    private func sampledColors(
        maximumDeltaE: Double, project: (PerceptualColor) -> PerceptualColor, chord: (PerceptualColor, PerceptualColor, Double) -> PerceptualColor
    ) -> [(color: PerceptualColor, location: Double)] {
        let stops = rampStops
        let errorLimit = maximumDeltaE.isFinite && maximumDeltaE > 0 ? maximumDeltaE : PerceptualColor.jnd / 4
        let body = stops.adjacentPairs().flatMap { pair in
            let span = pair.1.location - pair.0.location
            func sample(_ t: Double) -> PerceptualColor { interpolate(pair.0.color, pair.1.color, ratio: t) }
            func subdivide(from: Double, left: PerceptualColor, to: Double, right: PerceptualColor, depth: Int) -> [(color: PerceptualColor, location: Double)] {
                let range = to - from
                let midpoint = from + range * 0.5
                let center = sample(midpoint)
                func differs(_ exact: PerceptualColor, at t: Double) -> Bool {
                    let expected = project(exact)
                    let approximate = chord(left, right, t)
                    return expected.composited(over: .black).deltaE(to: approximate.composited(over: .black)) > errorLimit
                        || expected.composited(over: .white).deltaE(to: approximate.composited(over: .white)) > errorLimit
                }
                return switch (depth, span) {
                case (10..., _), (_, 0): [(left, pair.0.location + span * from)]
                case _ where differs(center, at: 0.5) || differs(sample(from + range * 0.25), at: 0.25) || differs(sample(from + range * 0.75), at: 0.75):
                    subdivide(from: from, left: left, to: midpoint, right: center, depth: depth + 1) + subdivide(from: midpoint, left: center, to: to, right: right, depth: depth + 1)
                default: [(left, pair.0.location + span * from)]
                }
            }
            return subdivide(from: 0, left: pair.0.color, to: 1, right: pair.1.color, depth: 0)
        }
        return body + stops.suffix(1).map { stop in (stop.color, stop.location) }
    }

    // --- [INTERNALS]

    private var rampStops: [Stop] {
        switch geometry {
        case .mesh: []
        case .linear, .radial, .angular: stops
        }
    }

    private func interpolate(_ lhs: PerceptualColor, _ rhs: PerceptualColor, ratio: Double) -> PerceptualColor {
        switch interpolation {
        case .oklch(let hueMode): lhs.mixed(with: rhs, ratio: ratio, in: .oklch, hue: hueMode, premultiplied: true)
        case .oklab: lhs.mixed(with: rhs, ratio: ratio, in: .oklab, premultiplied: true)
        case .displayP3Linear: lhs.mixed(with: rhs, ratio: ratio, in: .displayP3Linear, premultiplied: true)
        case .sRGBLinear: lhs.mixed(with: rhs, ratio: ratio, in: .sRGBLinear, premultiplied: true)
        }
    }
}
