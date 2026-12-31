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

    struct Sample {
        let id: UUID?
        let location: Double
        let color: PerceptualColor
        let components: [CGFloat]
    }

    private struct ProjectionFailure: Error {}

    public var stops: IdentifiedArrayOf<Stop> { didSet { stops = Self.normalized(stops) } }
    public var interpolation: PerceptualColor.Interpolation

    public init(stops: some Sequence<Stop> = [], interpolation: PerceptualColor.Interpolation = .oklch(.shorter)) {
        self.stops = Self.ordered(stops)
        self.interpolation = interpolation
    }

    public init(colors: some Sequence<PerceptualColor>, interpolation: PerceptualColor.Interpolation = .oklch(.shorter)) {
        self.init(distributing: Array(colors).lazy.map { color in Stop(color: color, location: 0) }, interpolation: interpolation)
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self = try Self(stops: values.decode([Stop].self, forKey: .stops), interpolation: values.decode(PerceptualColor.Interpolation.self, forKey: .interpolation))
    }

    private init(distributing stops: some Collection<Stop>, interpolation: PerceptualColor.Interpolation) {
        let span = Double(max(stops.count - 1, 1))
        self.stops = IdentifiedArray(uniqueElements: stops.enumerated().lazy.map { index, stop in Stop(color: stop.color, location: Double(index) / span, id: stop.id) })
        self.interpolation = interpolation
    }

    // --- [STOPS]

    public func distributed() -> Self { Self(distributing: stops, interpolation: interpolation) }

    private static func ordered(_ stops: some Sequence<Stop>) -> IdentifiedArrayOf<Stop> {
        let bounded = stops.lazy.map { stop in Stop(color: stop.color, location: stop.location.isFinite ? min(max(stop.location, 0), 1) : 0, id: stop.id) }
        return IdentifiedArray(bounded.sorted { lhs, rhs in lhs.location < rhs.location }) { first, _ in first }
    }

    private static func normalized(_ stops: IdentifiedArrayOf<Stop>) -> IdentifiedArrayOf<Stop> {
        let locations = chain(chain([0], stops.lazy.map(\.location)), [1])
        return locations.adjacentPairs().allSatisfy { earlier, later in earlier <= later } ? stops : ordered(stops)
    }

    // --- [SAMPLING]

    public func color(at location: Double) -> PerceptualColor? {
        let next = stops.partitioningIndex { stop in !(stop.location <= location) }
        return stops[..<next].last.map { left in stops[next...].first.map { right in mixed(left, right, ratio: (location - left.location) / (right.location - left.location)) } ?? left.color }
            ?? stops.first?.color
    }

    public func average(ignoringAlpha: Bool = false) -> PerceptualColor? {
        let source = ignoringAlpha ? Self(stops: stops.lazy.map { stop in Stop(color: stop.color.withAlpha(1), location: stop.location, id: stop.id) }, interpolation: interpolation) : self
        let samples = source.sampled(samplesPerSegment: interpolation == .linear ? 1 : 1 << 10) { color in
            (color, [])
        } chord: { start, end, ratio in
            start.color.mixed(with: end.color, ratio: ratio, in: .linear)
        } emission: { sample in
            (location: sample.location, color: sample.color)
        }
        let (leading, trailing) = (samples.prefix(1).map { sample in (location: 0.0, color: sample.color) }, samples.suffix(1).map { sample in (location: 1.0, color: sample.color) })
        let intervals = (leading + samples + trailing).adjacentPairs().filter { start, end in start.location < end.location }
        let area = intervals.reduce(SIMD4<Double>.zero) { area, interval in area + mean(interval.0.color, interval.1.color) * (interval.1.location - interval.0.location) }
        let ends: [PerceptualColor] = intervals.flatMap { start, end in [start.color, end.color] }
        let headroom: Double? = ends.lazy.filter { color in color.alpha > 0 }.compactMap(\.headroom).max()
        return switch (samples.count, area.w > 0) {
        case (0, _): nil
        case (1, true): samples[0].color
        case (_, true): PerceptualColor(xyz: SIMD3(area.x, area.y, area.z) / area.w, alpha: area.w, headroom: headroom)
        case (_, false): .clear
        }
    }

    public func evenlySpaced(_ count: Int, resolution: Int = 1 << 7) -> [PerceptualColor] {
        let steps = max(resolution, 1)
        let grid = (0...steps).map { step in Double(step) / Double(steps) }
        let interior = stops.adjacentPairs().flatMap { left, right in
            [0.25, 0.5, 0.75].map { share in left.location + (right.location - left.location) * share }.filter { location in location > left.location && location < right.location }
        }
        let knots = (grid + stops.map(\.location) + interior).sorted().uniqued().flatMap { location in
            let tied = stops[stops.partitioningIndex { stop in stop.location >= location }...].prefix(2)
            let isJump = location > 0 && tied.count == 2 && tied.allSatisfy { stop in stop.location == location }
            let colors = (isJump ? tied.prefix(1).map(\.color) : []) + [color(at: location)].compacted()
            return colors.map { color in (location: location, color: color) }
        }
        let travelled = knots.adjacentPairs().reductions(0.0) { total, pair in total + pair.0.color.visibleDistance(to: pair.1.color) }
        func sample(at distance: Double) -> PerceptualColor? {
            let end = min(travelled.partitioningIndex { reached in reached >= distance }, knots.count - 1)
            let start = max(end - 1, 0)
            let share = (distance - travelled[start]) / (travelled[end] - travelled[start])
            let location = knots[start].location + (knots[end].location - knots[start].location) * share
            return travelled[end] > distance && location < knots[end].location ? color(at: location) : knots[end].color
        }
        return stops.isEmpty
            ? []
            : (0..<max(count, 0)).compactMap { index in index > 0 && index == count - 1 ? knots.last?.color : sample(at: (travelled.last ?? 0) * (count > 1 ? Double(index) / Double(count - 1) : 0.5))
            }
    }

    private func mixed(_ left: Stop, _ right: Stop, ratio: Double) -> PerceptualColor { left.color.mixed(with: right.color, ratio: ratio, in: interpolation) }

    // --- [APPROXIMATION]

    public func approximated(in space: PerceptualColor.Interpolation, premultiplied: Bool = true, maximumDeltaE: Double = PerceptualColor.jnd / 4, samplesPerSegment: Int = 1 << 10) -> Self {
        func approximation() -> Self {
            let samples = sampled(maximumDeltaE: maximumDeltaE, samplesPerSegment: samplesPerSegment) { color in
                (color, [])
            } chord: { start, end, ratio in
                start.color.mixed(with: end.color, ratio: ratio, in: space, premultiplied: premultiplied)
            } emission: { sample in
                Stop(color: sample.color, location: sample.location, id: sample.id ?? UUID())
            }
            var result = self
            result.interpolation = space
            result.stops = IdentifiedArray(uniqueElements: samples)
            return result
        }
        return space == interpolation && premultiplied ? self : approximation()
    }

    func sampled<Output, Failure: Error>(
        maximumDeltaE: Double = PerceptualColor.jnd / 4, samplesPerSegment: Int, projection: (PerceptualColor) throws(Failure) -> (color: PerceptualColor, components: [CGFloat]),
        chord: (Sample, Sample, Double) throws(Failure) -> PerceptualColor, emission: (Sample) throws(Failure) -> Output
    ) throws(Failure) -> [Output] {
        let limit = maximumDeltaE > 0 ? maximumDeltaE : PerceptualColor.jnd / 4
        func projected(_ color: PerceptualColor, at location: Double, id: UUID? = nil) throws(Failure) -> Sample {
            let shown = try projection(color)
            return Sample(id: id, location: location, color: shown.color, components: shown.components)
        }
        func run(from left: Stop, to right: Stop, _ first: Sample, _ last: Sample) throws(Failure) -> [Output] {
            var outputs: [Output] = []
            func middle(_ start: Sample, _ end: Sample) throws(Failure) -> Sample? {
                let location = start.location + (end.location - start.location) / 2
                let ratio = (location - left.location) / (right.location - left.location)
                return try location > start.location && location < end.location ? projected(mixed(left, right, ratio: ratio), at: location) : nil
            }
            func departs(_ sample: Sample?, _ start: Sample, _ end: Sample) throws(Failure) -> Bool {
                let distance = try sample.map { sample throws(Failure) in try sample.color.visibleDistance(to: chord(start, end, (sample.location - start.location) / (end.location - start.location)))
                }
                return distance.map { distance in distance > limit } ?? false
            }
            func division(_ start: Sample, _ end: Sample, _ known: Sample?) throws(Failure) -> (center: Sample, lower: Sample?, upper: Sample?)? {
                let center = try known == nil ? middle(start, end) : known
                let bendsAtCenter = try departs(center, start, end)
                let lower = try bendsAtCenter ? nil : center.flatMap { center throws(Failure) in try middle(start, center) }
                let bendsBelow = try departs(lower, start, end)
                let upper = try bendsAtCenter || bendsBelow ? nil : center.flatMap { center throws(Failure) in try middle(center, end) }
                let bendsAbove = try departs(upper, start, end)
                return bendsAtCenter || bendsBelow || bendsAbove ? center.map { center in (center, lower, upper) } : nil
            }
            func visit(_ start: Sample, _ end: Sample, _ known: Sample? = nil, budget: Int) throws(Failure) {
                switch try budget > 1 ? division(start, end, known) : nil {
                case (let center, let lower, let upper)?:
                    try visit(start, center, lower, budget: budget / 2)
                    try visit(center, end, upper, budget: budget - budget / 2)
                case nil: outputs.append(try emission(start))
                }
            }
            try visit(first, last, budget: left.location < right.location ? samplesPerSegment : 1)
            return outputs
        }
        let authored = try stops.map { stop throws(Failure) in (stop: stop, sample: try projected(stop.color, at: stop.location, id: stop.id)) }
        let runs = try authored.adjacentPairs().map { pair throws(Failure) in try run(from: pair.0.stop, to: pair.1.stop, pair.0.sample, pair.1.sample) }
        let last = try authored.suffix(1).map { end throws(Failure) in try emission(end.sample) }
        return runs.flatMap(\.self) + last
    }

    // --- [QUARTZ]

    public func cgGradient(in space: CGColorSpace? = nil, maximumDeltaE: Double = PerceptualColor.jnd / 4, samplesPerSegment: Int = 1 << 10) -> CGGradient? {
        (space ?? extendedLinearDisplayP3).flatMap { space in try? drawn(in: space, maximumDeltaE: maximumDeltaE, samplesPerSegment: samplesPerSegment) }
    }

    static func row(_ components: [CGFloat]?, in space: CGColorSpace) -> [CGFloat]? {
        components.flatMap { values in values.count == space.numberOfComponents + 1 && values.allSatisfy(\.isFinite) ? values : nil }
    }

    private func drawn(in space: CGColorSpace, maximumDeltaE: Double, samplesPerSegment: Int) throws(ProjectionFailure) -> CGGradient? {
        try ProjectionFailure.require([CGColorSpaceModel.monochrome, .rgb, .cmyk, .XYZ].contains(space.model), ProjectionFailure())
        let isDirect = space == extendedLinearDisplayP3
        func complete(_ components: [CGFloat]?) throws(ProjectionFailure) -> [CGFloat] { try ProjectionFailure.require(Self.row(components, in: space), or: ProjectionFailure()) }
        func represented(_ components: [CGFloat], headroom: Double?) throws(ProjectionFailure) -> PerceptualColor {
            let color = unsafe CGColor(colorSpace: space, components: components).flatMap(PerceptualColor.init(cgColor:))
            let shown = try ProjectionFailure.require(color, or: ProjectionFailure())
            return PerceptualColor(xyz: shown.xyz, alpha: shown.alpha, headroom: headroom)
        }
        func converted(_ color: PerceptualColor) throws(ProjectionFailure) -> (color: PerceptualColor, components: [CGFloat]) {
            let components = try complete(color.wideCGColor?.converted(to: space, intent: .relativeColorimetric, options: nil)?.components)
            return (try represented(components, headroom: color.headroom), components)
        }
        func direct(_ color: PerceptualColor) throws(ProjectionFailure) -> (color: PerceptualColor, components: [CGFloat]) {
            let linear = color.linear(.displayP3)
            return (color, try complete([linear.x, linear.y, linear.z, color.alpha].map { value in CGFloat(value) }))
        }
        let samples: [Sample] = try sampled(maximumDeltaE: maximumDeltaE, samplesPerSegment: samplesPerSegment, projection: isDirect ? direct : converted) {
            start, end, ratio throws(ProjectionFailure) in
            func mixture() -> [CGFloat] { zip(start.components, end.components).map { from, to in from + (to - from) * CGFloat(ratio) } }
            return try isDirect ? start.color.mixed(with: end.color, ratio: ratio, in: .linear, premultiplied: false) : represented(complete(mixture()), headroom: nil)
        } emission: { sample throws(ProjectionFailure) in
            sample
        }
        let isSolid = samples.count == 1
        let rows: [Sample] = isSolid ? samples + samples : samples
        let locations: [CGFloat] = isSolid ? [0, 1] : samples.map { sample in CGFloat(sample.location) }
        let components: [CGFloat] = rows.flatMap(\.components)
        let holdsPeak = space.model == .rgb && (CGColorSpaceUsesITUR_2100TF(space) || CGColorSpaceUsesExtendedRange(space))
        let peak: Double? = holdsPeak ? samples.lazy.compactMap(\.color.headroom).max() : nil
        return switch (rows.isEmpty, peak) {
        case (true, _): nil
        case (false, let peak?): unsafe CGGradient(headroom: Float(peak), colorSpace: space, colorComponents: components, locations: locations, count: locations.count)
        case (false, nil): unsafe CGGradient(colorSpace: space, colorComponents: components, locations: locations, count: locations.count)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PerceptualColor {
    fileprivate func visibleDistance(to other: Self) -> Double {
        max(composited(over: .black).deltaE(to: other.composited(over: .black)), composited(over: .white).deltaE(to: other.composited(over: .white)))
    }
}

private func mean(_ first: PerceptualColor, _ second: PerceptualColor) -> SIMD4<Double> {
    let (left, right) = (SIMD4(first.xyz * first.alpha, first.alpha), SIMD4(second.xyz * second.alpha, second.alpha))
    let sum = left + right
    return (sum / 2).replacing(with: left / 2 + right / 2, where: abs(sum) .> .greatestFiniteMagnitude)
}
