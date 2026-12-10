internal import Algorithms
public import CoreGraphics
internal import Foundation
public import SwiftUI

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
    case mesh(rows: Int, columns: Int, points: [MeshStop])
}

// --- [MODELS] --------------------------------------------------------------------------

public struct MeshStop: Codable, Hashable, Sendable {
    public var position: SIMD2<Double>
    public var color: PerceptualColor

    public init(position: SIMD2<Double>, color: PerceptualColor) {
        self.position = SIMD2(
            position.x.isFinite ? min(max(position.x, 0.0), 1.0) : 0.0,
            position.y.isFinite ? min(max(position.y, 0.0), 1.0) : 0.0,
        )
        self.color = color
    }
}

public struct ColorGradient: Codable, Hashable, Sendable {
    // --- [STOP]

    public struct Stop: Identifiable, Codable, Hashable, Sendable {
        public let id: UUID
        public var color: PerceptualColor
        public var location: Double {
            didSet { location = Self.normalizedLocation(location) }
        }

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
            guard let newValue else {
                stops = remaining
                return
            }
            let updated = Stop(color: newValue.color, location: newValue.location, id: id)
            let insertion = remaining.partitioningIndex { neighbor in neighbor.location > updated.location }
            stops = Array(remaining[..<insertion]) + [updated] + Array(remaining[insertion...])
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
        let prefixWeight = prefixSpan > 0 ? (first.color.xyz, first.color.alpha, prefixSpan) : (.zero, 0.0, 0.0)
        let suffixWeight = suffixSpan > 0 ? (last.color.xyz, last.color.alpha, suffixSpan) : (.zero, 0.0, 0.0)
        let inner = stops.adjacentPairs().reduce((xyz: prefixWeight.0 * prefixWeight.2, alpha: prefixWeight.1 * prefixWeight.2)) { acc, pair in
            let span = pair.1.location - pair.0.location
            guard span > 0 else { return acc }
            let midpoint = interpolate(pair.0.color, pair.1.color, ratio: 0.5)
            return (acc.xyz + midpoint.xyz * span, acc.alpha + midpoint.alpha * span)
        }
        let totalXYZ = inner.xyz + suffixWeight.0 * suffixWeight.2
        let totalAlpha = ignoreAlpha ? 1.0 : min(max(inner.alpha + suffixWeight.1 * suffixWeight.2, 0.0), 1.0)
        return PerceptualColor(xyz: totalXYZ, alpha: totalAlpha)
    }

    public func sampledStops(subdivisionsPerSegment: Int = 8) -> [SwiftUI.Gradient.Stop] {
        sampledColors(subdivisionsPerSegment: subdivisionsPerSegment).map { sample in
            SwiftUI.Gradient.Stop(color: sample.color.swiftUIColor, location: CGFloat(sample.location))
        }
    }

    public func shapeStyle(subdivisionsPerSegment: Int = 8) -> AnyShapeStyle {
        let swiftUIGradient = SwiftUI.Gradient(stops: sampledStops(subdivisionsPerSegment: subdivisionsPerSegment))
        switch geometry {
            case .linear(let angleDegrees):
                let radians = (90.0 - angleDegrees) * .pi / 180.0
                let dx = 0.5 * cos(radians)
                let dy = 0.5 * sin(radians)
                return AnyShapeStyle(
                    LinearGradient(
                        gradient: swiftUIGradient,
                        startPoint: UnitPoint(x: 0.5 - dx, y: 0.5 + dy),
                        endPoint: UnitPoint(x: 0.5 + dx, y: 0.5 - dy),
                    )
                )
            case .radial(let center, let startRatio, let endRatio):
                return AnyShapeStyle(
                    RadialGradient(
                        gradient: swiftUIGradient,
                        center: UnitPoint(x: center.x, y: center.y),
                        startRadius: CGFloat(max(0.0, startRatio) * 100.0),
                        endRadius: CGFloat(max(startRatio, endRatio) * 100.0),
                    )
                )
            case .angular(let center, let angleDegrees):
                return AnyShapeStyle(
                    AngularGradient(
                        gradient: swiftUIGradient,
                        center: UnitPoint(x: center.x, y: center.y),
                        angle: .degrees(angleDegrees),
                    )
                )
            case .mesh(let rows, let columns, let points):
                let safeRows = max(1, rows)
                let safeCols = max(1, columns)
                guard points.count == safeRows * safeCols else {
                    return AnyShapeStyle(LinearGradient(gradient: swiftUIGradient, startPoint: .top, endPoint: .bottom))
                }
                let positions = points.map { point in SIMD2(Float(point.position.x), Float(point.position.y)) }
                let colors = points.map(\.color.swiftUIColor)
                return AnyShapeStyle(MeshGradient(width: safeCols, height: safeRows, points: positions, colors: colors))
        }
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

    // --- [INTERNALS]

    private func sampledColors(subdivisionsPerSegment: Int) -> [(color: PerceptualColor, location: Double)] {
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
