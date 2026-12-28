internal import CoreGraphics
internal import EffectsLayout
internal import MemberwiseInit
internal import Rendering
internal import ShadingLayout
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Scatter: Hashable, Sendable {
    public enum Spread: Equatable, Sendable {
        case fixed
        case uniform(ClosedRange<Float>)
        case normal(mean: Float = 1, deviation: Float, within: ClosedRange<Float> = 0...4)
        case logNormal(median: Float = 1, deviation: Float, within: ClosedRange<Float> = 0...8)
        case power(exponent: Float, within: ClosedRange<Float>)
        case gamma(shape: Float, scale: Float, within: ClosedRange<Float> = 0...8)
        case poisson(mean: Float, within: ClosedRange<Float> = 0...16)
        case rain(millimetersPerHour: Float, unitsPerMeter: Float, within: ClosedRange<Float>)

        fileprivate var record: metal_distribution_parameters {
            switch self {
            case .fixed: .fixed
            case .uniform(let range): metal_distribution_parameters(law: .uniform, within: range)
            case .normal(let mean, let deviation, let range): metal_distribution_parameters(law: .normal, location: mean, spread: deviation, within: range)
            case .logNormal(let median, let deviation, let range): metal_distribution_parameters(law: .log_normal, location: median, spread: deviation, within: range)
            case .power(let exponent, let range): metal_distribution_parameters(law: .power, spread: exponent, within: range)
            case .gamma(let shape, let scale, let range): metal_distribution_parameters(law: .gamma, location: scale, spread: shape, within: range)
            case .poisson(let mean, let range): metal_distribution_parameters(law: .poisson, location: mean, within: range)
            case .rain(let rate, let units, let range): metal_distribution_parameters(law: .marshall_palmer, location: rate, spread: units, within: range)
            }
        }
    }

    @MemberwiseInit(.public) public struct Attitude: Equatable, Sendable {
        public var turn: SIMD3<Float> = .zero
        public var spread: SIMD3<Float> = .zero
        public var rate: SIMD3<Float> = .zero

        fileprivate var record: metal_attitude_parameters { metal_attitude_parameters(turn: .init(turn), spread: .init(spread), rate: .init(rate)) }
    }

    @MemberwiseInit(.public) public struct Motion: Equatable, Sendable {
        public var launch: Double = 0
        public var fall: SIMD2<Float> = .zero
        public var wander: Double = 0
        public var wanderRate: Double = 0
    }

    public var spacing: Double
    public var size: Varying
    public var density: Varying = 0.35
    public var brightness: Varying = 0
    public var evenness: Double = 0
    public var levels: Int = 1
    public var growth: Double = 0
    public var rise: Double = 0
    public var life: Double = 0
    public var onset: Double = 0.5
    public var parallax: Double = 0
    public var seed: UInt32 = 0
    public var sizes: Spread? = nil
    public var gains: Spread? = nil
    public var variation: SIMD2<Float> = .zero
    public var attitude: Attitude = .init()
    public var motion: Motion = .init()
    public var separation: Double? = nil
    public var attractor: Coverage? = nil
    public var attraction: Double = 0
    public var layers: Int = 1
    public var recession: Double = 1

    public func hash(into hasher: inout Hasher) {
        hasher.combine(spacing)
        hasher.combine(seed)
    }

    private var coverages: [Coverage] { [density, size, brightness].compactMap(\.follows) + [attractor].compactMap(\.self) }

    internal var needsLight: Bool { coverages.contains(where: \.needsLight) }
    internal var readsPicture: Bool { coverages.contains(where: \.readsPicture) }

    internal func pictures(in size: CGSize, with other: Self? = nil) -> [Image] {
        let sources = (coverages + (other?.coverages ?? [])).compactMap(\.pictured)
        return sources.enumerated().filter { index, source in sources.firstIndex(of: source) == index }.compactMap { _, source in source.picture(in: size)?.image }
    }

    public var drivers: EffectDriver { coverages.reduce(life > 0 || motion.wander > 0 || attitude.rate != .zero ? .clock : []) { drivers, coverage in drivers.union(coverage.drivers) } }

    var effectiveLevels: Int { min(max(levels, 1), Int(metal_scatter_levels)) }
    var effectiveSpacing: Double {
        let pitch = Float(spacing)
        return Double(pitch.isFinite ? max(pitch, .ulpOfOne) : .ulpOfOne)
    }

    private var numbers: (density: Varying, size: Varying, gain: Varying, attractor: Varying) {
        let growth = growth.isFinite ? max(0, growth) : 0
        let largest = 2 * effectiveSpacing * exp2(-growth - max(0, growth - 1) * Double(effectiveLevels - 1))
        return (
            density: Varying(min(max(density.value, 0), 1), follows: density.follows, least: density.least), size: Varying(min(max(size.value, 0), largest), follows: size.follows, least: size.least),
            gain: Varying(exp2(brightness.value), follows: brightness.follows, least: brightness.least), attractor: Varying(1, follows: attractor)
        )
    }

    internal func members<Record: BitwiseCopyable>(at path: KeyPath<Record, metal_scatter_parameters>, in frame: EffectFrame) -> [FieldMember<Record>] {
        let numbers = numbers
        let channels: [(path: KeyPath<metal_scatter_parameters, metal_varying_parameters>, number: Varying)] = [
            (\.density, numbers.density), (\.size, numbers.size), (\.gain, numbers.gain), (\.attractor, numbers.attractor)
        ]
        return channels.compactMap { channel in
            channel.number.amount(in: frame).control.following.map { following in
                var following = following
                following.reach = .element
                return .varying(path.appending(path: channel.path).appending(path: \.value), following: following)
            }
        }
    }

    internal func record(
        at time: Double, travel: SIMD2<Float> = .zero, zoom: Double? = nil, stream: Any.Type = Scatter.self,
        masks: (density: Bool, size: Bool, gain: Bool, attractor: Bool) = (false, false, false, false)
    ) -> shader_scatter {
        let levels = effectiveLevels
        let cell = effectiveSpacing
        func finite(_ value: Double) -> Float {
            let packed = Float(value)
            return packed.isFinite ? packed : 0
        }
        let growth = finite(growth)
        let rise = finite(rise)
        func graded(_ stops: Float) -> metal_distribution_parameters {
            let span = exp2(stops * Float(levels))
            return stops == 0 ? .fixed : metal_distribution_parameters(law: .power, spread: 2 / stops, least: min(1, span), most: max(1, span))
        }
        let evenness = min(max(finite(evenness), 0), 1)
        let numbers = numbers
        let density = numbers.density.record(at: time, textured: masks.density)
        let radius = numbers.size.record(at: time, textured: masks.size)
        let gain = numbers.gain.record(at: time, textured: masks.gain)
        let pull = numbers.attractor.record(at: time, textured: masks.attractor)
        func number(_ value: shader_varying) -> metal_varying_parameters { metal_varying_parameters(coverage: .init(), value: value.value, least: value.coverage.kind == .constant ? 1 : value.least) }
        var elements = metal_scatter_parameters(density: number(density), size: number(radius), gain: number(gain), spacing: Float(cell), levels: UInt32(levels))
        elements.attractor = number(pull)
        elements.size_spread = sizes?.record ?? graded(growth)
        elements.gain_spread = gains?.record ?? graded(rise)
        elements.ranks = SIMD4(growth < 0 ? -1 : 1, rise < 0 ? -1 : 1, 0, 0)
        elements.variation = variation
        elements.attitude = attitude.record
        elements.seed = metal_seed_parameters(seed: Int32(bitPattern: seed), draw: 0, stream: stream)
        elements.travel = travel
        elements.fall = motion.fall
        elements.evenness = evenness
        elements.separation = separation.map { share in min(max(finite(share), 0), 1) * Float(cell) } ?? evenness * Float(cell)
        elements.attraction = pull.coverage.kind == .constant ? 0 : finite(attraction)
        elements.launch = max(0, finite(motion.launch))
        elements.wander = max(0, finite(motion.wander))
        elements.wander_rate = max(0, finite(motion.wanderRate))
        elements.lifetime = max(0, finite(life))
        elements.onset = min(max(finite(onset), 0), 1)
        elements.time = finite(time)
        elements.zoom = finite(zoom ?? 0)
        elements.parallax = finite(parallax)
        elements.recession = max(1, finite(recession))
        elements.layers = UInt32(min(max(layers, 1), Int(metal_scatter_layers)))
        elements.fade = self.density.follows?.drivers.contains(.clock) == true ? 0.1 : 0
        elements.flying = zoom == nil ? 0 : 1
        return shader_scatter(density: density.coverage, size: radius.coverage, gain: gain.coverage, attractor: pull.coverage, elements: elements)
    }
}

extension metal_scatter_parameters {
    fileprivate init(density: metal_varying_parameters, size: metal_varying_parameters, gain: metal_varying_parameters, spacing: Float, levels: UInt32) {
        self.init()
        self.density = density
        self.size = size
        self.gain = gain
        self.spacing = spacing
        self.levels = levels
    }
}

extension metal_distribution_parameters {
    internal static let fixed = Self(law: .fixed, least: 0, most: 1)

    internal init(law: metal_distribution_code, location: Float = 0, spread: Float = 0, least: Float, most: Float) {
        self.init(table: .init(), law: law, location: location, spread: spread, least: least, most: most, reserved: 0)
    }

    fileprivate init(law: metal_distribution_code, location: Float = 0, spread: Float = 0, within range: ClosedRange<Float>) {
        self.init(law: law, location: location, spread: spread, least: range.lowerBound, most: range.upperBound)
    }
}
