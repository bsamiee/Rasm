public import CoreGraphics
internal import EffectsLayout
internal import ImagingLayout
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Starfield: DrawnEffect {
    @MemberwiseInit(.public) public struct PlacementMasks: Sendable {
        public var density: (any MTLTexture)? = nil
        public var size: (any MTLTexture)? = nil
        public var brightness: (any MTLTexture)? = nil
        public var attractor: (any MTLTexture)? = nil

        fileprivate var varying: (density: Bool, size: Bool, gain: Bool, attractor: Bool) { (density != nil, size != nil, brightness != nil, attractor != nil) }

        fileprivate func inputs(for scatter: Scatter?) throws(RenderingError) -> [(Coverage?, (any MTLTexture)?)] {
            let inputs = Array(zip([scatter?.density.follows, scatter?.size.follows, scatter?.brightness.follows, scatter?.attractor], [density, size, brightness, attractor]))
            try RenderingError.require(inputs.allSatisfy { field, texture in field?.readsPicture != true || texture != nil }, .requiredInput)
            try RenderingError.require(inputs.allSatisfy { field, texture in texture == nil || (scatter != nil && field?.readsPicture != false) }, .parameters)
            return inputs
        }

        fileprivate static func shared(_ image: (any MTLTexture)?, for scatter: Scatter?) -> Self {
            func picture(_ coverage: Coverage?) -> (any MTLTexture)? { coverage?.readsPicture == true ? image : nil }
            return Self(density: picture(scatter?.density.follows), size: picture(scatter?.size.follows), brightness: picture(scatter?.brightness.follows), attractor: picture(scatter?.attractor))
        }
    }

    @MemberwiseInit(.public) public struct Clustering: Equatable, Sendable {
        public var places: Scatter
        public var members: Double
        public var place: UnitPoint? = nil
        public var shape: metal_cluster_parameters = .open

        public static func at(_ place: UnitPoint, radius: Double, members: Double, shape: metal_cluster_parameters = .globular) -> Self {
            Self(places: Scatter(spacing: 16 * max(1, radius), size: Varying(radius), density: 1, evenness: 1), members: members, place: place, shape: shape)
        }

        fileprivate func record(in size: CGSize, at time: Double, masks: PlacementMasks) -> shader_scatter {
            let side = max(min(size.width, size.height), 1)
            let half = places.effectiveSpacing / 2
            let offset = place.map { place in SIMD2(Float(Double((place.x - 0.5) * size.width / side) - half), Float(Double((place.y - 0.5) * size.height / side) - half)) }
            var record = places.record(at: time, travel: offset ?? .zero, stream: Self.self, masks: masks.varying)
            let count = Float(Double(record.elements.gain.value) * members)
            record.elements.gain.value = count.isFinite ? max(0, count) : 0
            return record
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
    public var dustRange: ClosedRange<Float> = 0.42...0.68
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

    private func record(
        in size: CGSize, pixels: SIMD2<Float>, context: EffectContext, colors: Int, starMasks: PlacementMasks = .init(), clusterMasks: PlacementMasks = .init()
    ) -> (stars: shader_scatter, clusters: shader_scatter?, sky: Starfield_layer) {
        func finite(_ value: Double) -> Float { Float(value).isFinite ? Float(value) : 0 }
        func bounded(_ value: Double, _ range: ClosedRange<Float> = 0...Float.greatestFiniteMagnitude) -> Float { min(max(finite(value), range.lowerBound), range.upperBound) }
        let time = context.time.isFinite ? context.time : 0
        let exposure = Double(bounded(shutter))
        func drifted(_ seconds: Double) -> SIMD2<Float> { SIMD2(finite(Double(drift.x) * seconds), finite(Double(drift.y) * seconds)) }
        var scatter = placement(in: size).record(at: time, travel: drifted(time), zoom: flight.isFinite && flight != 0 ? flight * time : nil, stream: Self.self, masks: starMasks.varying)
        let centers = clusters?.record(in: size, at: time, masks: clusterMasks)
        let stated = SIMD2(abs(finite(radiusVariationStops)), abs(finite(brightnessVariationStops)))
        scatter.elements.variation = pointwiseMax(scatter.elements.variation, stated)
        scatter.elements.separation = positionJitter.map { jitter in (1 - bounded(jitter, 0...1)) * scatter.elements.spacing } ?? scatter.elements.separation
        let haloShare = bounded(halo, 0...1)
        let light = metal_star_parameters(
            population: metal_population_parameters(elements: scatter.elements, clusters: centers?.elements ?? .init(), cluster: clusters?.shape ?? .init()), instrument: .init(),
            streak: drifted(exposure), zenith: .init(x: 0, y: finite(view.radians), z: finite(zenith.radians)),
            extinction: .init(x: bounded(Double(airOpacity.x)), y: bounded(Double(airOpacity.y)), z: bounded(Double(airOpacity.z))), flight: finite(flight * exposure), instrument_radius: 0,
            halo: haloShare, halo_radius: bounded(haloRadius), halo_falloff: bounded(haloFalloff, 1.01...8), spikes: bounded(spikes, 0...(1 - haloShare)), spike_length: bounded(rayLength),
            spike_width: bounded(rayWidth, .ulpOfOne...Float.greatestFiniteMagnitude), spike_count: Float(min(max(0, points), Int(metal_star_most_spikes))),
            spike_angle: finite(rotation.radians.remainder(dividingBy: 2 * .pi)), twinkle: abs(finite(twinkle)), twinkle_rate: abs(finite(rate)), twinkle_color: bounded(twinkleColor, 0...1),
            shutter: Float(exposure), floor: bounded(floor, .leastNormalMagnitude...Float.greatestFiniteMagnitude), crowding: bounded(crowding))
        let (frame, within) = GeneratedLayer.centered(in: pixels)
        let sky = Starfield_layer(
            stars: light, frame: frame, within: within, starColorCount: UInt32(colors - 1),
            nebula: .field(octaves: Double(bounded(cloudOctaves, 1...Float.greatestFiniteMagnitude)), scale: CGFloat(finite(Double(cloudSize)))), nebulaDensity: bounded(cloudCover, 0...1),
            nebulaGain: nebula.map { stops in finite(exp2(stops)) } ?? 0, dust: bounded(dust), dimming: bounded(dimming, 0...1), dustBand: dustRange, extinction: extinction,
            nebulaPower: bounded(nebulaPower), densityAlignment: (bounded(nebulaAlignment, 0...1), bounded(dustAlignment, 0...1)))
        return (scatter, centers, sky)
    }

    public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        let colors = colors(in: context)
        let drawn = record(in: size, pixels: SIMD2(Float(size.width), Float(size.height)), context: context, colors: colors.count)
        let record = shader_starfield(stars: drawn.stars.coverage, clusters: drawn.clusters?.coverage ?? .init(), sky: drawn.sky, colors: UInt32(colors.count))
        let reach = stars.needsLight || clusters?.places.needsLight == true ? size : .zero
        return EffectDraw(ProceduralFunction.starfield, record, colors: colors, images: stars.pictures(in: size, with: clusters?.places), reach: reach)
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

    // --- [ENCODING]

    public func encode(
        source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        let pictures = stars.pictures(in: context.size(of: destination), with: clusters?.places)
        try RenderingError.require(pictures.dropFirst().allSatisfy { $0 == pictures.first }, .requiredInput)
        try encode(
            source: source, destination: destination, context: context, session: session, into: &graph, starMasks: .shared(image, for: stars), clusterMasks: .shared(image, for: clusters?.places))
    }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context: EffectContext, session: ComputeEffectSession, into graph: inout PassGraph, starMasks: PlacementMasks = .init(),
        clusterMasks: PlacementMasks = .init()
    ) throws(RenderingError) {
        try destination.requireExtent(of: [source])
        let starInputs = try starMasks.inputs(for: stars)
        let clusterInputs = try clusterMasks.inputs(for: clusters?.places)
        let colors = colors(in: context)
        let drawn = record(
            in: context.size(of: destination), pixels: SIMD2(Float(source.width), Float(source.height)), context: context, colors: colors.count, starMasks: starMasks, clusterMasks: clusterMasks)
        let elementFields = try Self.coverages(
            drawn.stars, inputs: starInputs, at: \.stars.population.elements, source: source, context: context, session: session.instance(ObjectIdentifier(Self.self)), graph: &graph)
        let clusterFields =
            try drawn.clusters.map { record throws(RenderingError) in
                try Self.coverages(
                    record, inputs: clusterInputs, at: \.stars.population.clusters, source: source, context: context, session: session.instance(ObjectIdentifier(Clustering.self)), graph: &graph)
            } ?? []
        let table = try GeneratedLayer.table(colors, in: context, for: source.pixelFormat, on: graph.commandQueue.device)
        try GeneratedLayer.encode(Self.self, over: source, into: destination, context: context, session: session, graph: &graph, composite: .init(alpha: .sourceAtop)) { layer throws(RenderingError) in
            try drawn.sky.passes(coloring: table, attaching: elementFields + clusterFields, into: layer)
        }
    }

    private static func coverages(
        _ record: shader_scatter, inputs: [(Coverage?, (any MTLTexture)?)], at path: WritableKeyPath<Starfield_layer, metal_scatter_parameters>, source: any MTLTexture, context: EffectContext,
        session: ComputeEffectSession, graph: inout PassGraph
    ) throws(RenderingError) -> [(WritableKeyPath<Starfield_layer, metal_table_texture>, (any MTLTexture)?)] {
        let textures = try GeneratedLayer.coverages(of: record, like: source, context: context, session: session, graph: &graph) { index, field in
            let (shape, texture) = inputs[index]
            return (shape.map { _ in field }, texture)
        }
        return zip(GeneratedLayer.coverageChannels, textures).map { channel, texture in (path.appending(path: channel).appending(path: \.coverage), texture) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension shader_scatter { fileprivate var coverage: shader_scatter_coverage { .init(density: density, size: size, gain: gain, attractor: attractor) } }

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
