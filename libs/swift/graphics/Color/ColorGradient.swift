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
        self.init(ordered: stops.enumerated().lazy.map { index, stop in Stop(color: stop.color, location: Double(index) / span, id: stop.id) }, interpolation: interpolation)
    }

    private init(ordered stops: some Sequence<Stop>, interpolation: PerceptualColor.Interpolation) {
        self.stops = IdentifiedArray(uniqueElements: stops)
        self.interpolation = interpolation
    }

    // --- [STOPS] -----------------------------------------------------------------------

    public var headroom: Double? { stops.lazy.compactMap(\.color.headroom).max() }

    public func distributed() -> Self { Self(distributing: stops, interpolation: interpolation) }

    private static func ordered(_ stops: some Sequence<Stop>) -> IdentifiedArrayOf<Stop> {
        let bounded = stops.lazy.map { stop in Stop(color: stop.color, location: stop.location.isFinite ? min(max(stop.location, 0), 1) : 0, id: stop.id) }
        return IdentifiedArray(bounded.sorted { lhs, rhs in lhs.location < rhs.location }) { first, _ in first }
    }

    private static func normalized(_ stops: IdentifiedArrayOf<Stop>) -> IdentifiedArrayOf<Stop> {
        let bounded = (stops.first?.location ?? 0) >= 0 && (stops.last?.location ?? 1) <= 1
        return bounded && stops.adjacentPairs().allSatisfy { earlier, later in earlier.location <= later.location } ? stops : ordered(stops)
    }

    // --- [SAMPLING] --------------------------------------------------------------------

    public func color(at location: Double) -> PerceptualColor? { stops.isEmpty ? nil : color(at: location, before: stops.partitioningIndex { stop in !(stop.location <= location) }) }

    private func color(at location: Double, before next: Int) -> PerceptualColor {
        switch next {
        case stops.startIndex: return stops[next].color
        case stops.endIndex: return stops[next - 1].color
        default:
            let (left, right) = (stops[next - 1], stops[next])
            return mixed(left, right, ratio: (location - left.location) / (right.location - left.location))
        }
    }

    public func mapSamples<Output, Failure: Error>(count: Int, _ transform: (PerceptualColor) throws(Failure) -> Output) throws(Failure) -> [Output] {
        try stops.samples(count: count, through: 1, by: \.location, matching: >) { location, next throws(Failure) in try transform(color(at: location, before: next)) }
    }

    public func average(ignoringAlpha: Bool = false, maximumDeltaE: Double = PerceptualColor.jnd / 4, samplesPerSegment: Int = 1 << 10) -> PerceptualColor? {
        var area = SIMD4<Double>.zero
        var headroom: Double?
        var previous: (location: Double, color: PerceptualColor)?
        func add(_ first: PerceptualColor, _ last: PerceptualColor, width: Double) {
            switch width {
            case ...0: return
            default:
                area += mean(first, last) * width
                let visible = PerceptualColor.peak(first.alpha > 0 ? first.headroom : nil, last.alpha > 0 ? last.headroom : nil)
                headroom = PerceptualColor.peak(headroom, visible)
            }
        }
        sample(maximumDeltaE: maximumDeltaE, samplesPerSegment: interpolation == .linear ? 1 : samplesPerSegment, ignoringAlpha: ignoringAlpha) { color in
            (color, [])
        } chord: { start, end, ratio in
            start.color.mixed(with: end.color, ratio: ratio, in: .linear)
        } emit: { current in
            add(previous?.color ?? current.color, current.color, width: current.location - (previous?.location ?? 0))
            previous = (current.location, current.color)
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
        case _ where count > Int.max / MemoryLayout<PerceptualColor>.stride: return []
        case (_, let first?) where stops.count == 1: return Array(repeating: first.color, count: count)
        default: break
        }
        let start = max(stops.startIndex, stops.partitioningIndex { stop in stop.location > 0 } - 1)
        let origin = (stop: start, ratio: 1.0, color: stops[start].color, distance: 0.0)
        let minimum = interpolation == .oklch(.longer) ? 4 : 2
        let steps = Double(max(resolution, 1))
        let intervals = stops.indices.dropFirst(start + 1).lazy.flatMap { end in
            let width = stops[end].location - stops[end - 1].location
            let divisions =
                switch width {
                case 0: end + 1 < stops.endIndex && stops[end + 1].location == stops[end].location ? 0 : 1
                case _ where interpolation == .linear && stops[end - 1].location.nextUp == stops[end].location: 1
                default: max(minimum, Int((steps * width).rounded(.up)))
                }
            return (0..<divisions).lazy.map { index in (stop: end, ratio: Double(index + 1) / Double(divisions)) }
        }
        let travelled = intervals.lazy.reductions(origin) { previous, step in
            let color = step.ratio == 1 ? stops[step.stop].color : mixed(stops[step.stop - 1], stops[step.stop], ratio: step.ratio)
            return (step.stop, step.ratio, color, previous.distance + previous.color.visibleDistance(to: color))
        }
        let knots = resolution <= Int.max / MemoryLayout.stride(ofValue: origin) ? Array(travelled) : []
        let last = knots.last ?? origin
        return knots.samples(count: count, through: last.distance, by: \.distance, matching: >=) { distance, upper in
            switch upper {
            case knots.endIndex: return last.color
            case _ where upper == 0 || distance == knots[upper].distance: return knots[upper].color
            default:
                let (lower, end) = (knots[upper - 1], knots[upper])
                let (left, right) = (stops[end.stop - 1], stops[end.stop])
                let fraction = (distance - lower.distance) / (end.distance - lower.distance)
                let from = lower.stop == end.stop ? lower.ratio : 0
                return left.location == right.location ? end.color : mixed(left, right, ratio: from.addingProduct(end.ratio - from, fraction))
            }
        }
    }

    private func mixed(_ left: Stop, _ right: Stop, ratio: Double) -> PerceptualColor { left.color.mixed(with: right.color, ratio: ratio, in: interpolation) }

    // --- [APPROXIMATION] ---------------------------------------------------------------

    public func mapSamples<Output, Failure: Error>(
        in space: PerceptualColor.Interpolation, premultiplied: Bool = true, maximumDeltaE: Double = PerceptualColor.jnd / 4, samplesPerSegment: Int = 1 << 10,
        _ transform: (Double, PerceptualColor) throws(Failure) -> Output
    ) throws(Failure) -> [Output] {
        switch space {
        case interpolation where premultiplied: try stops.map { stop throws(Failure) in try transform(stop.location, stop.color) }
        default:
            try mapped(in: space, premultiplied: premultiplied, maximumDeltaE: maximumDeltaE, samplesPerSegment: samplesPerSegment) { sample throws(Failure) in
                try transform(sample.location, sample.color)
            }
        }
    }

    public func approximated(in space: PerceptualColor.Interpolation, premultiplied: Bool = true, maximumDeltaE: Double = PerceptualColor.jnd / 4, samplesPerSegment: Int = 1 << 10) -> Self {
        switch space {
        case interpolation where premultiplied: return self
        default:
            let samples = mapped(in: space, premultiplied: premultiplied, maximumDeltaE: maximumDeltaE, samplesPerSegment: samplesPerSegment) { sample in
                Stop(color: sample.color, location: sample.location, id: sample.id ?? UUID())
            }
            return Self(ordered: samples, interpolation: space)
        }
    }

    private func mapped<Output, Failure: Error>(
        in space: PerceptualColor.Interpolation, premultiplied: Bool, maximumDeltaE: Double, samplesPerSegment: Int, _ transform: (Sample) throws(Failure) -> Output
    ) throws(Failure) -> [Output] {
        try sampled(
            maximumDeltaE: maximumDeltaE, samplesPerSegment: samplesPerSegment, projection: { color throws(Failure) in (color, []) },
            chord: { start, end, ratio throws(Failure) in start.color.mixed(with: end.color, ratio: ratio, in: space, premultiplied: premultiplied) }, emission: transform)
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
            func division(_ start: Sample, _ end: Sample, _ known: Sample?) throws(Failure) -> (center: Sample, lower: Sample?, upper: Sample?)? {
                func departs(_ sample: Sample?) throws(Failure) -> Bool {
                    switch sample {
                    case nil: return false
                    case let sample?:
                        let color = try chord(start, end, (sample.location - start.location) / (end.location - start.location))
                        return sample.color.visibleDistance(to: color) > limit
                    }
                }
                switch try known == nil ? middle(start, end) : known {
                case nil: return nil
                case let center? where try departs(center): return (center, nil, nil)
                case let center?:
                    let lower = try middle(start, center)
                    let bendsBelow = try departs(lower)
                    let upper = try bendsBelow ? nil : middle(center, end)
                    let bendsAbove = try departs(upper)
                    return bendsBelow || bendsAbove ? (center, lower, upper) : nil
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
        let source = stops.lazy.map { stop in ignoringAlpha ? Stop(color: stop.color.withAlpha(1), location: stop.location, id: stop.id) : stop }
        switch source.first {
        case nil: return
        case let first?:
            let start = try projected(first.color, at: first.location, id: first.id)
            let last = try source.dropFirst().folded(from: (stop: first, sample: start)) { left, right throws(Failure) in
                let end = try projected(right.color, at: right.location, id: right.id)
                try run(from: left.stop, to: right, left.sample, end)
                return (right, end)
            }
            try emit(last.sample)
        }
    }

    // --- [QUARTZ] ----------------------------------------------------------------------

    public func cgGradient(in space: CGColorSpace? = nil, maximumDeltaE: Double = PerceptualColor.jnd / 4, samplesPerSegment: Int = 1 << 10) -> CGGradient? {
        (space ?? extendedLinearDisplayP3).flatMap { space in try? drawn(in: space, maximumDeltaE: maximumDeltaE, samplesPerSegment: samplesPerSegment) }
    }

    static func row(_ components: [CGFloat]?, in space: CGColorSpace) -> [CGFloat]? {
        components.flatMap { values in values.count == space.numberOfComponents + 1 && values.allSatisfy(\.isFinite) ? values : nil }
    }

    private func drawn(in space: CGColorSpace, maximumDeltaE: Double, samplesPerSegment: Int) throws(ProjectionFailure) -> CGGradient? {
        let width = space.numberOfComponents + 1
        let limit = Int.max / MemoryLayout<CGFloat>.stride / width
        try ProjectionFailure.require(!stops.isEmpty && stops.count <= limit, ProjectionFailure())
        var locations: [CGFloat] = []
        var components: [CGFloat] = []
        locations.reserveCapacity(stops.count)
        components.reserveCapacity(stops.count * width)
        func append(_ location: Double) throws(ProjectionFailure) {
            try ProjectionFailure.require(locations.count < limit, ProjectionFailure())
            locations.append(CGFloat(location))
        }
        switch (space.model, Gamut.extendedLinear(space)) {
        case (.rgb, let gamut?):
            let exact = interpolation == .linear && stops.adjacentPairs().allSatisfy { left, right in left.color.alpha == right.color.alpha }
            try sample(maximumDeltaE: maximumDeltaE, samplesPerSegment: exact ? 1 : samplesPerSegment) { color throws(ProjectionFailure) in
                (color, [])
            } chord: { start, end, ratio throws(ProjectionFailure) in
                start.color.mixed(with: end.color, ratio: ratio, in: .linear, premultiplied: false)
            } emit: { sample throws(ProjectionFailure) in
                let linear = sample.color.linear(gamut)
                try ProjectionFailure.require(all(abs(linear) .<= .greatestFiniteMagnitude), ProjectionFailure())
                try append(sample.location)
                components.append(addingCapacity: width) { row in
                    row.append(CGFloat(linear.x))
                    row.append(CGFloat(linear.y))
                    row.append(CGFloat(linear.z))
                    row.append(CGFloat(sample.color.alpha))
                }
            }
        case (.monochrome, _), (.rgb, nil), (.cmyk, _), (.XYZ, _):
            func represented(_ color: CGColor?) throws(ProjectionFailure) -> PerceptualColor { try ProjectionFailure.require(color.flatMap(PerceptualColor.init(cgColor:)), or: ProjectionFailure()) }
            try sample(maximumDeltaE: maximumDeltaE, samplesPerSegment: samplesPerSegment) { color throws(ProjectionFailure) in
                let converted = color.cgColor(in: space)
                let row = try ProjectionFailure.require(Self.row(converted?.components, in: space), or: ProjectionFailure())
                return (try represented(converted), row)
            } chord: { start, end, ratio throws(ProjectionFailure) in
                let row = zip(start.components, end.components).map { from, to in (1 - CGFloat(ratio)) * from + CGFloat(ratio) * to }
                try ProjectionFailure.require(row.allSatisfy(\.isFinite), ProjectionFailure())
                return try represented(unsafe CGColor(colorSpace: space, components: row))
            } emit: { sample throws(ProjectionFailure) in
                try append(sample.location)
                components.append(contentsOf: sample.components)
            }
        default: return nil
        }
        switch locations.count {
        case 1:
            locations = [0, 1]
            components += components
        default: break
        }
        let holdsPeak = space.model == .rgb && (CGColorSpaceUsesITUR_2100TF(space) || CGColorSpaceUsesExtendedRange(space))
        let peak = holdsPeak ? headroom : nil
        return switch peak {
        case let peak?: unsafe CGGradient(headroom: Float(peak), colorSpace: space, colorComponents: components, locations: locations, count: locations.count)
        case nil: unsafe CGGradient(colorSpace: space, colorComponents: components, locations: locations, count: locations.count)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Collection {
    fileprivate func samples<Output, Failure: Error>(
        count: Int, through extent: Double, by position: @escaping (Element) -> Double, matching boundary: @escaping (Double, Double) -> Bool, _ transform: (Double, Index) throws(Failure) -> Output
    ) throws(Failure) -> [Output] {
        let size = isEmpty || count > Int.max / MemoryLayout<Output>.stride ? 0 : Swift.max(0, count)
        let positions = (0..<size).lazy.reductions((distance: 0.0, next: startIndex)) { previous, index in
            let distance = extent * (size == 1 ? 0.5 : Double(index) / Double(size - 1))
            let next = index > 0 && index == size - 1 ? self.endIndex : self[previous.next...].firstIndex { boundary(position($0), distance) } ?? self.endIndex
            return (distance, next)
        }
        return try positions.dropFirst().map { position throws(Failure) in try transform(position.distance, position.next) }
    }
}

extension PerceptualColor {
    fileprivate func visibleDistance(to other: Self) -> Double {
        alpha == 1 && other.alpha == 1
            ? deltaE(to: other) : max(composited(over: .black).deltaE(to: other.composited(over: .black)), composited(over: .white).deltaE(to: other.composited(over: .white)))
    }
}

private func mean(_ first: PerceptualColor, _ second: PerceptualColor) -> SIMD4<Double> {
    let (left, right) = (SIMD4(first.xyz * first.alpha, first.alpha), SIMD4(second.xyz * second.alpha, second.alpha))
    let sum = left + right
    return (sum / 2).replacing(with: left / 2 + right / 2, where: abs(sum) .> .greatestFiniteMagnitude)
}
