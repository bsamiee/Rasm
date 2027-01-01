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

    public func average(ignoringAlpha: Bool = false, maximumDeltaE: Double = PerceptualColor.jnd / 4, samplesPerSegment: Int = 1 << 10) -> PerceptualColor? {
        var area = SIMD4<Double>.zero
        var headroom: Double?
        var previous: Sample?
        func add(_ first: PerceptualColor, _ last: PerceptualColor, width: Double) {
            area += width > 0 ? mean(first, last) * width : .zero
            let visible = PerceptualColor.peak(first.alpha > 0 ? first.headroom : nil, last.alpha > 0 ? last.headroom : nil)
            headroom = width > 0 ? PerceptualColor.peak(headroom, visible) : headroom
        }
        sample(maximumDeltaE: maximumDeltaE, samplesPerSegment: interpolation == .linear ? 1 : samplesPerSegment, ignoringAlpha: ignoringAlpha) { color in
            (color, [])
        } chord: { start, end, ratio in
            start.color.mixed(with: end.color, ratio: ratio, in: .linear)
        } emit: { current in
            add(previous?.color ?? current.color, current.color, width: current.location - (previous?.location ?? 0))
            previous = current
        }
        return previous.map { last in
            add(last.color, last.color, width: 1 - last.location)
            return switch stops.count {
            case 1: last.color.alpha > 0 ? last.color : .clear
            default: area.w > 0 ? PerceptualColor(xyz: SIMD3(area.x, area.y, area.z) / area.w, alpha: area.w, headroom: headroom) : .clear
            }
        }
    }

    public func evenlySpaced(_ count: Int, resolution: Int = 1 << 7) -> [PerceptualColor] {
        switch (count, stops.first) {
        case (...0, _), (_, nil): return []
        default: break
        }
        let steps = max(resolution, 1)
        let grid = (0...steps).lazy.map { step in Double(step) / Double(steps) }
        let interior = stops.adjacentPairs().flatMap { left, right in
            let first = grid.partitioningIndex { place in place > left.location }
            let shares: [Double] = interpolation == .oklch(.longer) ? [0.25, 0.5, 0.75] : first != grid.endIndex && grid[first] < right.location ? [] : [0.5]
            return shares.map { share in left.location + (right.location - left.location) * share }.filter { location in location > left.location && location < right.location }
        }
        let knots = chain(chain(grid, stops.lazy.map(\.location)), interior).sorted().uniqued().flatMap { location in
            let tied = stops[stops.partitioningIndex { stop in stop.location >= location }...].prefix(2)
            let isJump = location > 0 && tied.count == 2 && tied.allSatisfy { stop in stop.location == location }
            let colors = (isJump ? tied.prefix(1).map(\.color) : []) + [color(at: location)].compacted()
            return colors.map { color in (location: location, color: color) }
        }
        let travelled = knots.adjacentPairs().reductions(0.0) { total, pair in total + pair.0.color.visibleDistance(to: pair.1.color) }
        func sample(at distance: Double) -> PerceptualColor? {
            let end = min(travelled.partitioningIndex { reached in reached >= distance }, knots.count - 1)
            let start = max(end - 1, 0)
            let span = travelled[end] - travelled[start]
            let share = span > 0 ? (distance - travelled[start]) / span : 0
            let location = knots[start].location + (knots[end].location - knots[start].location) * share
            return travelled[end] > distance && location < knots[end].location ? color(at: location) : knots[end].color
        }
        return (0..<count).compactMap { index in index > 0 && index == count - 1 ? knots.last?.color : sample(at: (travelled.last ?? 0) * (count > 1 ? Double(index) / Double(count - 1) : 0.5)) }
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
        var outputs: [Output] = []
        outputs.reserveCapacity(stops.count)
        try sample(maximumDeltaE: maximumDeltaE, samplesPerSegment: samplesPerSegment, projection: projection, chord: chord) { sample throws(Failure) in outputs.append(try emission(sample)) }
        return outputs
    }

    private func sample<Failure: Error>(
        maximumDeltaE: Double = PerceptualColor.jnd / 4, samplesPerSegment: Int, ignoringAlpha: Bool = false,
        projection: (PerceptualColor) throws(Failure) -> (color: PerceptualColor, components: [CGFloat]), chord: (Sample, Sample, Double) throws(Failure) -> PerceptualColor,
        emit: (Sample) throws(Failure) -> Void
    ) throws(Failure) {
        let limit = maximumDeltaE > 0 ? maximumDeltaE : PerceptualColor.jnd / 4
        func projected(_ color: PerceptualColor, at location: Double, id: UUID? = nil) throws(Failure) -> Sample {
            let shown = try projection(color)
            return Sample(id: id, location: location, color: shown.color, components: shown.components)
        }
        func run(from left: Stop, to right: Stop, _ first: Sample, _ last: Sample) throws(Failure) {
            func middle(_ start: Sample, _ end: Sample) throws(Failure) -> Sample? {
                let location = start.location + (end.location - start.location) / 2
                let ratio = (location - left.location) / (right.location - left.location)
                return try location > start.location && location < end.location ? projected(mixed(left, right, ratio: ratio), at: location) : nil
            }
            func departs(_ sample: Sample?, _ start: Sample, _ end: Sample) throws(Failure) -> Bool {
                switch sample {
                case nil: return false
                case let sample?:
                    let color = try chord(start, end, (sample.location - start.location) / (end.location - start.location))
                    return sample.color.visibleDistance(to: color) > limit
                }
            }
            func division(_ start: Sample, _ end: Sample, _ known: Sample?) throws(Failure) -> (center: Sample, lower: Sample?, upper: Sample?)? {
                switch try known == nil ? middle(start, end) : known {
                case nil: return nil
                case let center?:
                    let bendsAtCenter = try departs(center, start, end)
                    let lower = try bendsAtCenter ? nil : middle(start, center)
                    let bendsBelow = try departs(lower, start, end)
                    let upper = try bendsAtCenter || bendsBelow ? nil : middle(center, end)
                    let bendsAbove = try departs(upper, start, end)
                    return bendsAtCenter || bendsBelow || bendsAbove ? (center, lower, upper) : nil
                }
            }
            func visit(_ start: Sample, _ end: Sample, _ known: Sample? = nil, budget: Int) throws(Failure) {
                switch try budget > 1 ? division(start, end, known) : nil {
                case (let center, let lower, let upper)?:
                    try visit(start, center, lower, budget: budget / 2)
                    try visit(center, end, upper, budget: budget - budget / 2)
                case nil: try emit(start)
                }
            }
            try visit(first, last, budget: left.location < right.location ? samplesPerSegment : 1)
        }
        var previous: (stop: Stop, sample: Sample)?
        try stops.forEach { authored throws(Failure) in
            let stop = ignoringAlpha ? Stop(color: authored.color.withAlpha(1), location: authored.location, id: authored.id) : authored
            let sample = try projected(stop.color, at: stop.location, id: stop.id)
            try previous.map { left throws(Failure) in try run(from: left.stop, to: stop, left.sample, sample) }
            previous = (stop, sample)
        }
        try previous.map { end throws(Failure) in try emit(end.sample) }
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
        let width = space.numberOfComponents + 1
        let limit = Int.max / MemoryLayout<CGFloat>.stride / width
        let holdsPeak = space.model == .rgb && (CGColorSpaceUsesITUR_2100TF(space) || CGColorSpaceUsesExtendedRange(space))
        var peak: Double?
        var locations: [CGFloat] = []
        var components: [CGFloat] = []
        try ProjectionFailure.require(stops.count <= limit, ProjectionFailure())
        locations.reserveCapacity(stops.count)
        components.reserveCapacity(stops.count * width)
        func append(_ sample: Sample, at location: CGFloat) throws(ProjectionFailure) {
            try ProjectionFailure.require(locations.count < limit, ProjectionFailure())
            locations.append(location)
            components.append(contentsOf: sample.components)
        }
        try sample(maximumDeltaE: maximumDeltaE, samplesPerSegment: samplesPerSegment, projection: isDirect ? direct : converted) { start, end, ratio throws(ProjectionFailure) in
            func mixture() -> [CGFloat] { zip(start.components, end.components).map { from, to in (1 - CGFloat(ratio)) * from + CGFloat(ratio) * to } }
            return try isDirect ? start.color.mixed(with: end.color, ratio: ratio, in: .linear, premultiplied: false) : represented(complete(mixture()), headroom: nil)
        } emit: { sample throws(ProjectionFailure) in
            peak = holdsPeak ? PerceptualColor.peak(peak, sample.color.headroom) : nil
            switch stops.count {
            case 1:
                try append(sample, at: 0)
                try append(sample, at: 1)
            default: try append(sample, at: CGFloat(sample.location))
            }
        }
        return switch (locations.isEmpty, peak) {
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
