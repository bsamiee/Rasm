public import CoreGraphics
internal import EffectsLayout
internal import Interface
internal import MemberwiseInit
internal import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

internal enum SkyFunction: String, EffectFunction {
    case stars = "effect_star_field"

    var name: String { "\(rawValue)_view" }
    var textureName: String? { rawValue }
    var usage: Shader.UsageType { .layerEffect }
    var dithersColor: Bool { true }
}

@MemberwiseInit(.public) public struct Starfield: DrawnEffect {
    @MemberwiseInit(.public) public struct Clustering: Equatable, Sendable {
        public var places: Scatter
        public var members: Double
        public var place: UnitPoint? = nil
        public var shape: metal_cluster_parameters = .open

        public static func at(_ place: UnitPoint, radius: Double, members: Double, shape: metal_cluster_parameters = .globular) -> Self {
            Self(places: Scatter(spacing: 16 * max(1, radius), size: Varying(radius), density: 1, evenness: 1), members: members, place: place, shape: shape)
        }

        fileprivate var scatter: Scatter {
            var scatter = places
            scatter.brightness.value += log2(max(members, 0))
            return scatter
        }

        fileprivate func record(in size: CGSize, at time: Double) -> metal_scatter_parameters {
            let side = max(min(size.width, size.height), 1)
            let half = places.effectiveSpacing / 2
            let offset = place.map { place in SIMD2(Float(Double((place.x - 0.5) * size.width / side) - half), Float(Double((place.y - 0.5) * size.height / side) - half)) }
            return scatter.record(at: time, travel: offset ?? .zero, stream: Self.self).elements
        }
    }

    public var stars: Scatter = Scatter(spacing: 1.0 / 130, size: 0.0009, brightness: -5.8, levels: 8, growth: 0.12, rise: 4.0 / 3)
    public var expectedCount: Int? = nil
    public var positionJitter: Double? = nil
    public var radiusVariationStops: Double = 0
    public var brightnessVariationStops: Double = 0
    public var clusters: Clustering? = nil
    public var drift: SIMD2<Float> = .zero
    public var flight: Double = 0
    public var shutter: Double = 0
    public var twinkle: Double = 0
    public var rate: Double = 3
    public var twinkleColor: Double = 0.3
    public var halo: Double = 0.02
    public var haloRadius: Double = 0.0018
    public var haloFalloff: Double = 1.5
    public var spikes: Double = 0
    public var points: Int = 4
    public var rotation: Angle = .zero
    public var rayWidth: Double = 1
    public var rayLength: Double = 0.006
    public var floor: Double = 1e-4
    public var crowding: Double = 4
    public var view: Angle = .degrees(40)
    public var zenith: Angle = .zero
    public var airOpacity: SIMD3<Float> = .zero
    public var palette: [Color] = [Color(red: 0.75, green: 0.86, blue: 1), Color(red: 1, green: 0.76, blue: 0.52)]
    public var warmShare: Double = 0.25
    public var nebula: Double? = nil
    public var nebulaColor: Color? = nil
    public var nebulaPower: Double = 2
    public var nebulaAlignment: Double = 1
    public var cloudSize: CGFloat = 0.3
    public var cloudOctaves: Double = 5
    public var cloudCover: Double = 0.7
    public var dust: Double = 0
    public var dustAlignment: Double = 1
    public var dustRange: ClosedRange<Float> = 0.17...0.98
    public var extinction: SIMD3<Float> = SIMD3(0.8, 1, 1.3)
    public var dimming: Double = 0

    public var drivers: EffectDriver { stars.drivers.union(clusters?.places.drivers ?? []).union(drift != .zero || flight != 0 || (twinkle != 0 && rate != 0) ? .clock : []) }

    public var authoredColors: Set<Color> { Set(palette + [nebulaColor].compactMap(\.self)) }

    // --- [DRAWING]

    private func colors(in context: EffectContext) -> [SIMD4<Float>] {
        let stated = (palette.isEmpty ? [.white] : palette).map(context.resolveRGBA)
        let last = 32
        let warm = min(max(Float(warmShare), 0), 1)
        let ramp = (0...last).map { index in
            let share = Float(index) / Float(last)
            let place = (share < warm ? share / (2 * warm) : 0.5 + (warm < 1 ? (share - warm) / (2 * (1 - warm)) : 0)) * Float(stated.count - 1)
            let lower = min(Int(place), stated.count - 1)
            return simd_mix(stated[lower], stated[min(lower + 1, stated.count - 1)], SIMD4(repeating: place - Float(lower)))
        }
        return ramp + [context.resolveColor(nebulaColor, fallback: \.accent)]
    }

    private func record(in frame: EffectFrame, colors: Int) -> effect_star_field {
        func finite(_ value: Double) -> Float { Float(value).isFinite ? Float(value) : 0 }
        func bounded(_ value: Double, _ range: ClosedRange<Float> = 0...Float.greatestFiniteMagnitude) -> Float { min(max(finite(value), range.lowerBound), range.upperBound) }
        let time = frame.context.time.isFinite ? frame.context.time : 0
        let exposure = Double(bounded(shutter))
        func drifted(_ seconds: Double) -> SIMD2<Float> { SIMD2(finite(Double(drift.x) * seconds), finite(Double(drift.y) * seconds)) }
        var field = effect_star_field()
        field.stars = placement(in: frame.bounds.size).record(at: time, travel: drifted(time), zoom: flight.isFinite && flight != 0 ? flight * time : nil, stream: Self.self).elements
        field.stars.variation = pointwiseMax(field.stars.variation, SIMD2(abs(finite(radiusVariationStops)), abs(finite(brightnessVariationStops))))
        field.stars.separation = positionJitter.map { jitter in (1 - bounded(jitter, 0...1)) * field.stars.spacing } ?? field.stars.separation
        field.clusters = clusters?.record(in: frame.bounds.size, at: time) ?? field.clusters
        field.cluster = clusters?.shape ?? field.cluster
        (field.spread.halo, field.spread.halo_radius, field.spread.halo_falloff) = (bounded(halo, 0...1), bounded(haloRadius), bounded(haloFalloff, 1.01...8))
        (field.spread.spikes, field.spread.spike_length) = (bounded(spikes, 0...(1 - field.spread.halo)), bounded(rayLength))
        (field.spread.spike_width, field.spread.spike_count) = (bounded(rayWidth, .ulpOfOne...Float.greatestFiniteMagnitude), Float(min(max(0, points), Int(effect_star_most_spikes))))
        (field.spread.spike_angle, field.spread.floor) = (finite(rotation.radians.remainder(dividingBy: 2 * .pi)), bounded(floor, .leastNormalMagnitude...Float.greatestFiniteMagnitude))
        (field.streak, field.flight, field.shutter, field.crowding) = (drifted(exposure), finite(flight * exposure), Float(exposure), bounded(crowding))
        field.zenith = .init(x: 0, y: finite(view.radians), z: finite(zenith.radians))
        field.extinction = .init(x: bounded(Double(airOpacity.x)), y: bounded(Double(airOpacity.y)), z: bounded(Double(airOpacity.z)))
        (field.twinkle, field.twinkle_rate, field.twinkle_color) = (abs(finite(twinkle)), abs(finite(rate)), bounded(twinkleColor, 0...1))
        (field.colors, field.gas_colors, field.gas) = (UInt32(colors - 1), 1, nebula.map { stops in finite(exp2(stops)) } ?? 0)
        (field.dust, field.dimming) = (bounded(dust), bounded(dimming, 0...1))
        field.reddening = .init(x: bounded(Double(extinction.x)), y: bounded(Double(extinction.y)), z: bounded(Double(extinction.z)))
        return field
    }

    private func members(of field: effect_star_field, in frame: EffectFrame) -> [FieldMember<effect_star_field>] {
        let side = Float(min(frame.bounds.width, frame.bounds.height))
        let body = Varying(1, follows: stars.density.follows, least: stars.density.least).amount(in: frame)
        func clouds(_ draw: UInt32) -> Field {
            let wavelength = Float(max(cloudSize.isFinite ? cloudSize : 0, 0.001)) * side
            var noise = field_noise()
            noise.place = field_placement(basis: .site, origin: .init(x: Float(frame.bounds.width) / 2, y: Float(frame.bounds.height) / 2, z: 0), turn: .init())
            noise.wavelength = .init(x: wavelength, y: wavelength, z: 0)
            (noise.basis, noise.seed) = (.perlin, stars.seed &+ draw)
            noise.octaves = metal_octaves_parameters(detail: Float(max(cloudOctaves.isFinite ? cloudOctaves : 1, 1) - 1), roughness: 0.5, lacunarity: 2, damping: 0, advection: 0, turn: 0)
            return Field(noise)
        }
        func gathered(_ clouds: Field, over range: ClosedRange<Float>, following alignment: Double, power: Double = 1) -> Following {
            let level = Following(clouds, at: Coverage.knots(from: range.lowerBound, to: range.upperBound, \.eased), lane: .y).answered
            let weight = body.scaled(from: 1 - min(max(alignment, 0), 1), to: 1).field
            return Following(level.combined(.product, with: weight.combined(.power, with: .value(Float(max(power, .ulpOfOne))))))
        }
        let (gas, dark) = (clouds(3), clouds(4))
        let cover = Float(min(max(cloudCover, 0), 1))
        let shining: [FieldMember<effect_star_field>] = [
            .varying(\.gas, following: gathered(gas, over: (1 - cover)...1, following: nebulaAlignment, power: nebulaPower).scaled(from: 0, to: Double(field.gas))),
            .varying(\.gas_color, following: Following(gas, lane: .y))
        ]
        let dimmed: [FieldMember<effect_star_field>] = [.varying(\.dust, following: gathered(dark, over: dustRange, following: dustAlignment).scaled(from: 0, to: Double(field.dust)))]
        return placement(in: frame.bounds.size).members(at: \.stars, in: frame) + (clusters?.scatter.members(at: \.clusters, in: frame) ?? []) + (field.gas > 0 && cover > 0 ? shining : []) + (field.dust > 0 ? dimmed : [])
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let colors = colors(in: frame.context)
        let field = record(in: frame, colors: colors.count)
        let reach = stars.needsLight || clusters?.places.needsLight == true ? frame.bounds.size : .zero
        return EffectDraw(SkyFunction.stars, field, members: members(of: field, in: frame), colors: colors, reach: reach, spread: .zero)
    }

    private func placement(in size: CGSize) -> Scatter {
        expectedCount.map { count in
            let aspect = Double(max(size.width, size.height) / max(min(size.width, size.height), .leastNormalMagnitude))
            let strata = (4 - exp2(2 - 2 * Double(stars.effectiveLevels))) / 3
            let layers = min(max(stars.layers, 1), Int(metal_scatter_layers))
            let recession = max(1, stars.recession)
            let depth = (0..<layers).reduce(0.0) { total, layer in total + pow(recession, Double(2 * layer)) }
            let held = min(max(stars.density.value, 0), 1) * strata * depth * aspect / (stars.effectiveSpacing * stars.effectiveSpacing)
            let share = Double(max(0, count)) / held
            var fitted = stars
            fitted.density.value *= share.isFinite ? min(share, 1) : 1
            fitted.spacing /= share.isFinite ? max(share, 1).squareRoot() : 1
            return fitted
        } ?? stars
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Scatter {
    public static func magnitudes(_ range: ClosedRange<Double>, slope: Double = 0.5, reference: Double = 3) -> Self {
        let decades = 0.4
        let stops = decades * log2(10.0)
        let rise = 2 * decades / slope
        let levels = (stops * (range.upperBound - range.lowerBound) / rise).rounded(.up)
        return Self(spacing: 1, size: 0.0007, brightness: Varying(stops * (reference - range.upperBound)), levels: Int(min(Double(metal_scatter_levels), max(1, levels))), rise: rise)
    }
}

extension metal_cluster_parameters {
    public static let globular = Self(core: 0.08, falloff: 1.1, flattening: 0, segregation: 0.15, knots: 0, knot_radius: 0.2, edge: 0.35, knot_count: 0)
    public static let open = Self(core: 0.4, falloff: 1, flattening: 0.4, segregation: 0, knots: 0.35, knot_radius: 0.22, edge: 0.5, knot_count: 4)
}

extension metal_cluster_parameters { public static func == (left: Self, right: Self) -> Bool { identical(left, right) } }

extension SurfaceEffect where Self == Starfield {
    public static var starfield: Self { Self() }
    public static var starCluster: Self {
        Self(stars: Scatter(spacing: 1.0 / 165, size: 0.001, density: Varying(1, follows: .clusters(), least: 0.05), brightness: -5.5, levels: 7, growth: 0.12, rise: 1.3))
    }
    public static var starFlight: Self { Self(flight: 0.7, shutter: 0.08) }
    public static var nakedEye: Self { Self(stars: .magnitudes(-1.5...6.5), expectedCount: 1350, halo: 0.1, haloRadius: 0.0016, view: .degrees(60)) }
    public static var globularCluster: Self { Self(stars: .magnitudes(0...7, slope: 0.36), expectedCount: 700, clusters: .at(.center, radius: 0.8, members: 60_000), halo: 0.08, view: .degrees(0.3)) }
}
