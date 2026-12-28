internal import EffectsLayout
internal import Encoding
internal import Foundation
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Scatter: Hashable, Sendable {
    @TaggedCodable(tag: "kind") public enum Spread: Equatable, Sendable {
        case fixed
        case uniform(_ within: ClosedRange<Float>)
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

    @DefaultedCodable @MemberwiseInit(.public) public struct Attitude: Equatable, Sendable {
        public var turn: SIMD3<Float> = .zero
        public var spread: SIMD3<Float> = .zero
        public var rate: SIMD3<Float> = .zero

        fileprivate var record: metal_attitude_parameters { metal_attitude_parameters(turn: .init(turn), spread: .init(spread), rate: .init(rate)) }
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Motion: Equatable, Sendable {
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
    public var attractor: Following? = nil
    public var attraction: Double = 0
    public var layers: Int = 1
    public var recession: Double = 1

    public func hash(into hasher: inout Hasher) {
        hasher.combine(spacing)
        hasher.combine(seed)
    }

    internal var followed: [Field] { [density, size, brightness].compactMap { number in number.follows?.field } + [attractor?.field].compactMap(\.self) }

    public var drivers: EffectDriver { EffectDriver(followed.map(\.drivers)).union(life > 0 || motion.wander > 0 || attitude.rate != .zero ? .clock : []) }

    var effectiveLevels: Int { min(max(levels, 1), Int(metal_scatter_levels)) }
    var effectiveSpacing: Double { Double(max(Float(spacing), .ulpOfOne)) }

    private var numbers: (density: Varying, size: Varying, gain: Varying) {
        let growth = max(0, growth)
        let largest = 2 * effectiveSpacing * exp2(-growth - max(0, growth - 1) * Double(effectiveLevels - 1))
        return (density: density, size: Varying(min(size.value, largest), follows: size.follows), gain: Varying(exp2(brightness.value), follows: brightness.follows))
    }

    internal func members<Record: BitwiseCopyable>(at path: KeyPath<Record, metal_scatter_parameters>) -> [FieldMember<Record>] {
        let (density, size, gain) = numbers
        return density.members(at: path.appending(path: \.density), reach: .element) + size.members(at: path.appending(path: \.size), reach: .element)
            + gain.members(at: path.appending(path: \.gain), reach: .element) + Varying(1, follows: attractor).members(at: path.appending(path: \.attractor), reach: .element)
    }

    internal func covered(at place: field_placement, softness: Float, stream: String) -> Field {
        Field(AuthoredRecord(field_scatter(elements: record(at: 0, stream: stream), place: place, clock: 0, drift: .zero, softness: softness, reading: .covered), members(at: \.elements)))
    }

    internal func record(at time: Double, travel: SIMD2<Float> = .zero, zoom: Double? = nil, stream: String, use: UInt32 = 1) -> metal_scatter_parameters {
        let (levels, cell, numbers) = (effectiveLevels, effectiveSpacing, numbers)
        func graded(_ stops: Float) -> metal_distribution_parameters {
            let span = exp2(stops * Float(levels))
            return stops == 0 ? .fixed : metal_distribution_parameters(law: .power, spread: 2 / stops, least: min(1, span), most: max(1, span))
        }
        var elements = metal_scatter_parameters()
        (elements.density, elements.size, elements.gain, elements.attractor) = (Float(numbers.density.value), Float(numbers.size.value), Float(numbers.gain.value), 1)
        (elements.spacing, elements.levels) = (Float(cell), UInt32(levels))
        elements.size_spread = sizes?.record ?? graded(Float(growth))
        elements.gain_spread = gains?.record ?? graded(Float(rise))
        elements.ranks = SIMD4(growth < 0 ? -1 : 1, rise < 0 ? -1 : 1, 0, 0)
        elements.variation = variation
        elements.attitude = attitude.record
        elements.seed = metal_seed_parameters(seed: seed, stream: stream).use(use)
        elements.travel = travel
        elements.fall = motion.fall
        (elements.evenness, elements.separation) = (Float(evenness), Float(min(max(separation ?? evenness, 0), 1) * cell))
        elements.attraction = attractor == nil ? 0 : Float(attraction)
        (elements.launch, elements.wander, elements.wander_rate) = (Float(motion.launch), Float(motion.wander), Float(motion.wanderRate))
        (elements.lifetime, elements.onset, elements.time, elements.zoom) = (Float(life), Float(onset), Float(time), Float(zoom ?? 0))
        (elements.parallax, elements.recession, elements.layers) = (Float(parallax), Float(recession), UInt32(clamping: layers))
        elements.fade = density.isMoving ? 0.1 : 0
        elements.flying = zoom == nil ? 0 : 1
        return elements
    }
}

extension Scatter? {
    internal func arguments(
        at time: Double, over extent: SIMD2<Float>, reading content: FieldPicture? = nil, stream: String, on device: any MTLDevice,
        made: (any PictureSource) throws(RenderingError) -> any MTLTexture = { _ throws(RenderingError) in throw .unmet(.requiredInput) }
    ) throws(RenderingError) -> [Pass.Argument] {
        let stated = AuthoredRecord(map { starts in starts.record(at: time, stream: stream) } ?? metal_scatter_parameters(), map { starts in starts.members(at: \.self) } ?? [])
        let conditions = FieldConditions(extent: extent, time: time, content: content)
        let lowered = try Result { () throws(FieldRefusal) in try stated.lowered(under: conditions) }.mapError { refusal in RenderingError(refusal) }.get()
        try RenderingError.require(!lowered.readsContent, .requiredInput)
        let pictures = try lowered.pictures.map { picture throws(RenderingError) in try picture.texture(on: device, made: made) }
        let chain = lowered.chain.isEmpty ? Data(count: RecordArena.alignment) : lowered.chain
        let usages = pictures.map { picture in PassResourceUsage(resource: picture, access: .read(stages: .dispatch)) }
        return [.bytes(Array(lowered.bytes)), .bytes(Array(chain + RecordRows(pictures.map(\.gpuResourceID)).bytes), accesses: usages), .value(extent)]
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
