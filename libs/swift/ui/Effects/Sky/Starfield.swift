public import Color
public import CoreGraphics
public import EffectsLayout
internal import Encoding
internal import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Starfield: DrawnEffect {
    @DefaultedCodable @MemberwiseInit(.public) public struct Clustering: Equatable, Sendable {
        public var places: Scatter
        public var members: Double
        public var place: UnitPoint? = nil
        public var shape: effect_cluster = .open

        fileprivate var scatter: Scatter {
            var scatter = places
            scatter.brightness.value += log2(max(members, 0))
            return scatter
        }

        public static func at(_ place: UnitPoint, radius: Double, members: Double, shape: effect_cluster = .globular) -> Self {
            Self(places: Scatter(spacing: 16 * max(1, radius), size: Varying(radius), density: 1, evenness: 1), members: members, place: place, shape: shape)
        }

        fileprivate func record(in size: CGSize, at time: Double) -> shading_scatter_settings {
            let side = max(min(size.width, size.height), 1)
            let half = places.effectiveSpacing / 2
            let offset = place.map { place in SIMD2(Float(Double((place.x - 0.5) * size.width / side) - half), Float(Double((place.y - 0.5) * size.height / side) - half)) }
            return scatter.record(at: time, travel: offset ?? .zero, stream: Starfield.stream, use: 2)
        }
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Instrument: Equatable, Sendable {
        public static let refractor = Self(.refractor, across: .degrees(0.2))
        public static let newtonian = Self(.newtonian, across: .degrees(0.3))
        public static let hubble = Self(.hubble, across: .degrees(0.04))

        @Init(label: "_") public var look: imaging_diffraction
        @Init(label: "across") public var field: Angle
        public var resolution: Int = 256

        fileprivate func spread(for textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> [any MTLTexture] {
            let side = max(resolution, 16)
            var star = look
            (star.scale, star.gamut) = (Float(side), frame.context.destination.stored(in: textures.destination.pixelFormat).linear.displayEncoding.gamut)
            star.iris.circumradius = imaging_iris_circumradius(star.iris.blades, star.iris.roundness)
            return try textures.session.prepared(of: Self.self, for: .init(ComputeEffectSession.RecordKey(star.held), side), into: &graph) { allocator throws(RenderingError) in
                [
                    try allocator.texture(width: side, height: side, pixelFormat: .rgba16Float, label: "Starfield.Instrument"),
                    try allocator.texture(width: side / 2 + 1, height: 1, pixelFormat: .r32Float, label: "Starfield.Reach")
                ]
            } filling: { [star] held, _ throws(RenderingError) in
                [.plan(star.held.plan(into: held[0], reaching: held[1]))]
            }.held
        }
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Twinkle: Equatable, Sendable {
        public var stops: Double = 0
        public var perSecond: Double = 3
        public var color: Double = 0.3
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Halo: Equatable, Sendable {
        public var share: Double = 0.02
        public var radius: Double = 0.0018
        public var falloff: Double = 1.5
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Spikes: Equatable, Sendable {
        public var share: Double = 0
        public var count: Int = 4
        public var rotation: Angle = .zero
        public var width: Double = 1
        public var length: Double = 0.006
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Air: Equatable, Sendable {
        public var opacity: SIMD3<Float> = .zero
        public var zenith: Angle = .zero
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Clouds: Equatable, Sendable {
        public var size: CGFloat = 0.3
        public var octaves: Double = 5
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Nebula: Equatable, Sendable {
        public var stops: Double = 0
        public var color: EffectColor = .theme(.accent)
        public var cover: Double = 0.7
        public var power: Double = 2
        public var alignment: Double = 1
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Dust: Equatable, Sendable {
        public var depth: Double = 0
        public var range: ClosedRange<Float> = 0.17...0.98
        public var alignment: Double = 1
        public var extinction: SIMD3<Float> = SIMD3(0.8, 1, 1.3)
    }

    private static let stream = "starfield"

    public var stars: Scatter = Scatter(spacing: 1.0 / 130, size: 0.0009, brightness: -5.8, levels: 8, growth: 0.12, rise: 4.0 / 3)
    public var expectedCount: Int? = nil
    public var positionJitter: Double? = nil
    public var radiusVariationStops: Double = 0
    public var brightnessVariationStops: Double = 0
    public var clusters: Clustering? = nil
    public var drift: SIMD2<Float> = .zero
    public var flight: Double = 0
    public var shutter: Double = 0
    public var twinkle: Twinkle = Twinkle()
    public var halo: Halo = Halo()
    public var spikes: Spikes = Spikes()
    public var instrument: Instrument? = nil
    public var floor: Double = 1e-4
    public var crowding: Double = 4
    public var view: Angle = .degrees(40)
    public var air: Air = Air()
    public var palette: [EffectColor] = [.stated(Color(red: 0.75, green: 0.86, blue: 1)), .stated(Color(red: 1, green: 0.76, blue: 0.52))]
    public var warmShare: Double = 0.25
    public var nebula: Nebula? = nil
    public var dust: Dust = Dust()
    public var clouds: Clouds = Clouds()
    public var dimming: Double = 0

    public var drivers: EffectDriver { stars.drivers.union(clusters?.places.drivers ?? []).union(drift != .zero || flight != 0 || (twinkle.stops != 0 && twinkle.perSecond != 0) ? .clock : []) }
    public var authoredColors: [EffectColor] { stellarColors + [gasColor] + stars.authoredColors + (clusters?.places.authoredColors ?? []) }

    private var stellarColors: [EffectColor] { palette.isEmpty ? [.white] : palette }
    private var gasColor: EffectColor { (nebula ?? Nebula()).color }

    public func draw(in frame: EffectFrame) -> EffectDraw { draw(in: frame, through: []) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let spread = try instrument.map { instrument throws(RenderingError) in try instrument.spread(for: textures, in: frame, into: &graph) } ?? []
        try encode([draw(in: frame, through: spread)], textures, in: frame, into: &graph)
    }

    private func draw(in frame: EffectFrame, through spread: [any MTLTexture]) -> EffectDraw {
        let colors = colors(in: frame.context)
        let placed = placement(in: frame.bounds.size)
        let field = Pass.attach(record(placed, in: frame, colors: colors.count), [(\.spread.instrument, spread.first), (\.spread.reach, spread.last)])
        var asked = field
        asked.crowding = stars.density.follows == nil ? field.crowding : 0
        asked.spread.instrument.handle = instrument == nil ? 0 : 1
        let refusal = frame.refusal(of: asked, by: unsafe effect_star_field_fits)
        return EffectDraw(
            field, members: members(of: field, stars: placed, in: frame), palette: colors, reach: .zero, reads: spread, dithers: true,
            refusal: refusal ?? (instrument != nil && spread.isEmpty ? .textureInputs : nil), refusals: instrument?.look.refusals ?? [])
    }

    private func colors(in context: EffectContext) -> [EffectContext.ResolvedColor] {
        let stated = stellarColors.map { color in color.resolved(in: context) }
        let last = 32
        let warm = min(max(Float(warmShare), 0), 1)
        let ramp = (0...last).map { index in
            let share = Float(index) / Float(last)
            let place = (share < warm ? share / (2 * warm) : 0.5 + (warm < 1 ? (share - warm) / (2 * (1 - warm)) : 0)) * Float(stated.count - 1)
            let lower = min(Int(place), stated.count - 1)
            return stated[lower].mixed(with: stated[min(lower + 1, stated.count - 1)], share: place - Float(lower))
        }
        return ramp + [gasColor.resolved(in: context)]
    }

    private func placement(in size: CGSize) -> Scatter {
        expectedCount.map { count in
            let aspect = Double(max(size.width, size.height) / max(min(size.width, size.height), .leastNormalMagnitude))
            let strata = (4 - exp2(2 - 2 * Double(stars.effectiveLevels))) / 3
            let layers = Int(shading_scatter_settings.held(Double(max(stars.layers, 1)), at: \.layers))
            let recession = max(1, stars.recession)
            let depth = (0..<layers).reduce(0.0) { total, _ in 1 + total * recession * recession }
            let held = shading_scatter_settings.held(stars.density.value, at: \.density) * strata * depth * aspect / (stars.effectiveSpacing * stars.effectiveSpacing)
            let share = Double(max(0, count)) / held
            var fitted = stars
            fitted.density.value *= share.isFinite ? min(share, 1) : 1
            fitted.spacing /= share.isFinite ? max(share, 1).squareRoot() : 1
            return fitted
        } ?? stars
    }

    private func record(_ placed: Scatter, in frame: EffectFrame, colors: Int) -> effect_star_field {
        let time = frame.context.time
        let exposure = max(0, shutter)
        func drifted(_ seconds: Double) -> SIMD2<Float> { SIMD2(Float(Double(drift.x) * seconds), Float(Double(drift.y) * seconds)) }
        var field = effect_star_field()
        field.stars = placed.record(at: time, travel: drifted(time), zoom: flight == 0 ? nil : flight * time, stream: Self.stream)
        field.stars.variation = pointwiseMax(field.stars.variation, SIMD2(Float(radiusVariationStops), Float(brightnessVariationStops)))
        field.stars.separation = positionJitter.map { jitter in (1 - Float(min(max(jitter, 0), 1))) * field.stars.spacing } ?? field.stars.separation
        field.clusters = clusters?.record(in: frame.bounds.size, at: time) ?? field.clusters
        field.cluster = clusters?.shape ?? field.cluster
        (field.spread.halo, field.spread.halo_radius, field.spread.halo_falloff) = (Float(halo.share), Float(halo.radius), Float(halo.falloff))
        (field.spread.spikes, field.spread.spike_length) = (Float(min(spikes.share, 1 - halo.share)), Float(spikes.length))
        (field.spread.spike_width, field.spread.spike_count) = (Float(spikes.width), Float(spikes.count))
        field.spread.instrument_radius = instrument.map { instrument in Float(instrument.field.radians / (2 * max(view.radians, .ulpOfOne))) } ?? 0
        (field.spread.spike_angle, field.spread.floor) = (Float(spikes.rotation.radians.remainder(dividingBy: 2 * .pi)), Float(floor))
        (field.streak, field.flight, field.shutter, field.crowding) = (drifted(exposure), Float(flight * exposure), Float(shutter), Float(crowding))
        (field.zenith, field.extinction, field.reddening) = (.init(x: 0, y: Float(view.radians), z: Float(air.zenith.radians)), .init(air.opacity), .init(dust.extinction))
        (field.twinkle, field.twinkle_rate, field.twinkle_color) = (Float(twinkle.stops), Float(twinkle.perSecond), Float(twinkle.color))
        (field.colors, field.gas_colors, field.gas) = (UInt32(colors - 1), 1, nebula.map { nebula in Float(exp2(nebula.stops)) } ?? 0)
        (field.dust, field.dimming) = (Float(dust.depth), Float(dimming))
        return field
    }

    private func members(of field: effect_star_field, stars: Scatter, in frame: EffectFrame) -> [FieldMember<effect_star_field>] {
        let side = Float(min(frame.bounds.width, frame.bounds.height))
        func shaped(_ use: UInt32) -> Field {
            let wavelength = Float(max(clouds.size, 0.001)) * side
            var noise = field_noise()
            noise.place = field_placement(basis: .site, origin: .init(x: Float(frame.bounds.width) / 2, y: Float(frame.bounds.height) / 2, z: 0), turn: .init())
            noise.wavelength = .init(x: wavelength, y: wavelength, z: 0)
            (noise.basis, noise.seed) = (.perlin, field.stars.seed.use(use).hashed)
            noise.octaves = shading_octaves(detail: Float(clouds.octaves - 1), roughness: 0.5, lacunarity: 2, damping: 0, advection: 0, turn: 0)
            return Field(noise)
        }
        func gathered(_ shape: Field, over range: ClosedRange<Float>, following alignment: Double, power: Double = 1) -> Following {
            let level = Following(shape, at: .steps(from: range.lowerBound, to: range.upperBound, \.eased), lane: .y).answered
            let weight = Varying(1, follows: stars.density.follows, least: 1 - min(max(alignment, 0), 1)).field
            return Following(level.combined(.product, with: weight.combined(.power, with: .value(Float(max(power, .ulpOfOne))))))
        }
        let gas = nebula ?? Nebula()
        let cover = Float(min(max(gas.cover, 0), 1))
        var shining: [FieldMember<effect_star_field>] {
            let shape = shaped(3)
            return [
                .varying(\.gas, following: gathered(shape, over: (1 - cover)...1, following: gas.alignment, power: gas.power).scaled(from: 0, to: Double(field.gas))),
                .varying(\.gas_color, following: Following(shape, lane: .y))
            ]
        }
        var dimmed: [FieldMember<effect_star_field>] { [.varying(\.dust, following: gathered(shaped(4), over: dust.range, following: dust.alignment).scaled(from: 0, to: Double(field.dust)))] }
        let placed: [FieldMember<effect_star_field>] = stars.members(at: \.stars)
        let clustered: [FieldMember<effect_star_field>] = clusters?.scatter.members(at: \.clusters) ?? []
        let parts: [[FieldMember<effect_star_field>]] = [placed, clustered, field.gas > 0 && cover > 0 ? shining : [], field.dust > 0 ? dimmed : []]
        return Array(parts.joined())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Scatter {
    public static func magnitudes(_ range: ClosedRange<Double>, slope: Double = 0.5, reference: Double = 3) -> Self {
        let decades = 0.4
        let stops = decades * log2(10.0)
        let rise = 2 * decades / slope
        let levels = (stops * (range.upperBound - range.lowerBound) / rise).rounded(.up)
        return Self(spacing: 1, size: 0.0007, brightness: Varying(stops * (reference - range.upperBound)), levels: Int(min(Double(shading_scatter_levels), max(1, levels))), rise: rise)
    }
}

extension SurfaceEffect where Self == Starfield {
    public static var starCluster: Self {
        Self(stars: Scatter(spacing: 1.0 / 165, size: 0.001, density: Varying(1, follows: .clusters(), least: 0.05), brightness: -5.5, levels: 7, growth: 0.12, rise: 1.3))
    }

    public static var starFlight: Self { Self(flight: 0.7, shutter: 0.08) }
    public static var nakedEye: Self { Self(stars: .magnitudes(-1.5...6.5), expectedCount: 1350, halo: Starfield.Halo(share: 0.1, radius: 0.0016), view: .degrees(60)) }
    public static var deepField: Self { Self(stars: .magnitudes(-2...8, slope: 0.34), expectedCount: 7_000, instrument: .hubble, view: .degrees(0.1)) }

    public static var globularCluster: Self {
        Self(stars: .magnitudes(0...7, slope: 0.36), expectedCount: 700, clusters: .at(.center, radius: 0.8, members: 60_000), halo: Starfield.Halo(share: 0.08), view: .degrees(0.3))
    }
}
