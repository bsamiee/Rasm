internal import Algorithms
public import CoreGraphics
internal import Encoding
public import Foundation
public import IdentifiedCollections
internal import MemberwiseInit
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct ColorGradient: Codable, Hashable, Sendable {
    @MemberwiseInit(.public) public struct Stop: Identifiable, Codable, Hashable, Sendable {
        public var color: PerceptualColor
        public var location: Double
        @Init(default: UUID()) public let id: UUID
    }

    public var stops: IdentifiedArrayOf<Stop> { didSet { stops = Self.ordered(stops) } }
    public var interpolation: PerceptualColor.Interpolation

    public init(stops: some Sequence<Stop> = [], interpolation: PerceptualColor.Interpolation = .oklch(.shorter)) {
        self.stops = Self.ordered(stops)
        self.interpolation = interpolation
    }

    public init(colors: some Sequence<PerceptualColor>, interpolation: PerceptualColor.Interpolation = .oklch(.shorter)) {
        self.init(distributing: Array(colors).lazy.map { color in Stop(color: color, location: 0) }, interpolation: interpolation)
    }

    private init(distributing stops: some Collection<Stop>, interpolation: PerceptualColor.Interpolation) {
        let span = Double(max(stops.count - 1, 1))
        self.stops = IdentifiedArray(uniqueElements: stops.enumerated().lazy.map { index, stop in Stop(color: stop.color, location: Double(index) / span, id: stop.id) })
        self.interpolation = interpolation
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self = try Self(stops: values.decode([Stop].self, forKey: .stops), interpolation: values.decode(PerceptualColor.Interpolation.self, forKey: .interpolation))
    }

    private static func ordered(_ stops: some Sequence<Stop>) -> IdentifiedArrayOf<Stop> {
        let bounded = stops.lazy.map { stop in Stop(color: stop.color, location: stop.location.isFinite ? min(max(stop.location, 0), 1) : 0, id: stop.id) }
        return IdentifiedArray(bounded.sorted { lhs, rhs in lhs.location < rhs.location }) { first, _ in first }
    }

    public func distributed() -> Self { Self(distributing: stops, interpolation: interpolation) }

    // --- [SAMPLING]

    public func color(at location: Double) -> PerceptualColor? {
        let next = stops.partitioningIndex { stop in !(stop.location <= location) }
        return stops[..<next].last.map { left in stops[next...].first.map { right in mixed(left, right, ratio: (location - left.location) / (right.location - left.location)) } ?? left.color }
            ?? stops.first?.color
    }

    private func mixed(_ left: Stop, _ right: Stop, ratio: Double) -> PerceptualColor { left.color.mixed(with: right.color, ratio: ratio, in: interpolation) }

    public func average(ignoringAlpha: Bool = false) -> PerceptualColor? {
        let source = ignoringAlpha ? Self(stops: stops.lazy.map { stop in Stop(color: stop.color.withAlpha(1), location: stop.location, id: stop.id) }, interpolation: interpolation) : self
        let samples = source.approximated(in: .linear).stops
        let ends = [samples.first.map { stop in (stop.color, 0.0) }, samples.last.map { stop in (stop.color, 1.0) }].compacted()
        let points = (ends.prefix(1) + samples.map { stop in (stop.color, stop.location) } + ends.dropFirst()).map { color, location in (SIMD4(color.xyz * color.alpha, color.alpha), location) }
        let area = points.adjacentPairs().reduce(SIMD4<Double>.zero) { area, pair in area + (pair.0.0 + pair.1.0) * ((pair.1.1 - pair.0.1) / 2) }
        let headroom = samples.lazy.filter { stop in stop.color.alpha > 0 }.compactMap(\.color.headroom).max()
        return samples.isEmpty ? nil : area.w > 0 ? PerceptualColor(xyz: SIMD3(area.x, area.y, area.z) / area.w, alpha: area.w, headroom: headroom) : .clear
    }

    public func evenlySpaced(_ count: Int, resolution: Int = 1 << 7) -> [PerceptualColor] {
        let steps = max(resolution, 1)
        let samples = (0...steps).compactMap { step in color(at: Double(step) / Double(steps)) }
        let travelled = samples.adjacentPairs().reductions(0.0) { total, pair in
            total + max(pair.0.composited(over: .black).deltaE(to: pair.1.composited(over: .black)), pair.0.composited(over: .white).deltaE(to: pair.1.composited(over: .white)))
        }
        return samples.isEmpty
            ? []
            : (0..<max(count, 0)).compactMap { index in
                let target = (travelled.last ?? 0) * (count > 1 ? Double(index) / Double(count - 1) : 0.5)
                let above = min(max(travelled.partitioningIndex { distance in distance >= target }, 1), travelled.count - 1)
                let step = travelled[above] - travelled[above - 1]
                return color(at: (Double(above - 1) + (step > 0 ? (target - travelled[above - 1]) / step : 0)) / Double(travelled.count - 1))
            }
    }

    public func approximated(in space: PerceptualColor.Interpolation, premultiplied: Bool = true, maximumDeltaE: Double = PerceptualColor.jnd / 4, samplesPerSegment: Int = 1 << 10) -> Self {
        func samples() -> [(color: PerceptualColor, location: Double)] {
            sampled(maximumDeltaE: maximumDeltaE, samplesPerSegment: samplesPerSegment) { from, to, ratio in from.mixed(with: to, ratio: ratio, in: space, premultiplied: premultiplied) }
        }
        return space == interpolation && premultiplied ? self : Self(stops: samples().lazy.map { color, location in Stop(color: color, location: location) }, interpolation: space)
    }

    private func sampled(maximumDeltaE: Double, samplesPerSegment: Int, chord: (PerceptualColor, PerceptualColor, Double) -> PerceptualColor) -> [(color: PerceptualColor, location: Double)] {
        let limit = maximumDeltaE > 0 ? maximumDeltaE : PerceptualColor.jnd / 4
        func departs(_ exact: PerceptualColor, from left: PerceptualColor, to right: PerceptualColor, at ratio: Double) -> Bool {
            let (expected, approximate) = (chord(exact, exact, 0), chord(left, right, ratio))
            return [PerceptualColor.black, .white].contains { backdrop in expected.composited(over: backdrop).deltaE(to: approximate.composited(over: backdrop)) > limit }
        }
        func subdivided(_ segment: (left: Stop, right: Stop), from lower: Double, _ left: PerceptualColor, to upper: Double, _ right: PerceptualColor, budget: Int) -> [(PerceptualColor, Double)] {
            func position(_ ratio: Double) -> Double { lower + (upper - lower) * ratio }
            func exact(_ ratio: Double) -> PerceptualColor { mixed(segment.left, segment.right, ratio: position(ratio)) }
            let middle = exact(0.5)
            let isCurved = budget > 1 && (departs(middle, from: left, to: right, at: 0.5) || [0.25, 0.75].contains { ratio in departs(exact(ratio), from: left, to: right, at: ratio) })
            return isCurved
                ? subdivided(segment, from: lower, left, to: position(0.5), middle, budget: budget / 2)
                    + subdivided(segment, from: position(0.5), middle, to: upper, right, budget: budget - budget / 2)
                : [(left, segment.left.location + (segment.right.location - segment.left.location) * lower)]
        }
        let body = stops.adjacentPairs().flatMap { left, right in subdivided((left, right), from: 0, left.color, to: 1, right.color, budget: left.location < right.location ? samplesPerSegment : 1) }
        return body + stops.suffix(1).map { stop in (stop.color, stop.location) }
    }

    // --- [CONVERSIONS]

    public func cgGradient(in space: CGColorSpace? = nil, maximumDeltaE: Double = PerceptualColor.jnd / 4, samplesPerSegment: Int = 1 << 10) -> CGGradient? {
        (space ?? extendedLinearDisplayP3).flatMap { space in
            func components(_ color: PerceptualColor) -> [CGFloat] { color.cgColor.converted(to: space, intent: .relativeColorimetric, options: nil)?.components ?? [] }
            let isConvertible = components(.black).count == space.numberOfComponents + 1
            let source = isConvertible ? (stops.count == 1 ? Self(colors: [stops[0].color, stops[0].color], interpolation: interpolation) : self) : Self()
            func blended(_ from: PerceptualColor, _ to: PerceptualColor, _ ratio: Double) -> PerceptualColor {
                let channels = zip(components(from), components(to)).map { start, end in start + (end - start) * CGFloat(ratio) }
                return unsafe CGColor(colorSpace: space, components: channels).flatMap(PerceptualColor.init(cgColor:)) ?? from
            }
            let isLinear = space == extendedLinearDisplayP3
            let samples = source.sampled(maximumDeltaE: maximumDeltaE, samplesPerSegment: samplesPerSegment) { from, to, ratio in
                isLinear ? from.mixed(with: to, ratio: ratio, in: .linear, premultiplied: false) : blended(from, to, ratio)
            }
            let (channels, locations) = (samples.flatMap { sample in components(sample.color) }, samples.map { sample in CGFloat(sample.location) })
            let headroom = samples.lazy.compactMap(\.color.headroom).max().map(Float.init)
            let bright = headroom.flatMap { headroom in unsafe CGGradient(headroom: headroom, colorSpace: space, colorComponents: channels, locations: locations, count: locations.count) }
            return switch (locations.isEmpty, bright) {
            case (true, _): nil
            case (false, let gradient?): gradient
            case (false, nil): unsafe CGGradient(colorSpace: space, colorComponents: channels, locations: locations, count: locations.count)
            }
        }
    }
}

@MemberwiseInit(.public) public struct GradientFill: Codable, Hashable, Sendable {
    public enum Geometry: Codable, Hashable, Sendable {
        case linear(angleDegrees: Double = 90)
        case radial(center: CGPoint = CGPoint(x: 0.5, y: 0.5), startRadiusRatio: Double = 0, endRadiusRatio: Double = 1)
        case angular(center: CGPoint = CGPoint(x: 0.5, y: 0.5), angleDegrees: Double = 90)
        case mesh(ColorMesh)
    }

    public var gradient: ColorGradient
    public var geometry: Geometry = .linear()
}
