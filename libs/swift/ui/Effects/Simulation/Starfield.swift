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
    @MemberwiseInit(.public) public struct Clustering: Equatable, Sendable {
        public var places: Scatter
        public var members: Double
        public var place: UnitPoint? = nil
        public var shape: ClusterParameters = .open

        public static func at(_ place: UnitPoint, radius: Double, members: Double, shape: ClusterParameters = .globular) -> Self {
            Self(places: Scatter(spacing: 16 * max(1, radius), size: Varying(radius), density: 1, evenness: 1), members: members, place: place, shape: shape)
        }

        fileprivate func record(in size: CGSize, at time: Double) -> ScatterUniforms {
            let side = max(min(size.width, size.height), 1)
            let half = places.effectiveSpacing / 2
            let offset = place.map { place in
                SIMD2(Float(Double((place.x - 0.5) * size.width / side) - half), Float(Double((place.y - 0.5) * size.height / side) - half))
            }
            var record = places.record(at: time, travel: offset ?? .zero, stream: Self.self)
            record.elements.gain.value *= Float(members)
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

    public var drivers: EffectDriver {
        stars.drivers.union(clusters?.places.drivers ?? []).union(drift != .zero || flight != 0 || (twinkle != 0 && rate != 0) ? .clock : [])
    }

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

    private func record(in size: CGSize, pixels: SIMD2<Float>, context: EffectContext, masks: (density: Bool, size: Bool, gain: Bool), colors: Int) -> (scatter: ScatterUniforms, sky: StarfieldLayer) {
        func finite(_ value: Double) -> Float { Float(value).isFinite ? Float(value) : 0 }
        func bounded(_ value: Double, _ range: ClosedRange<Float> = 0...Float.greatestFiniteMagnitude) -> Float { min(max(finite(value), range.lowerBound), range.upperBound) }
        let time = context.time.isFinite ? context.time : 0
        let exposure = Double(bounded(shutter))
        func drifted(_ seconds: Double) -> SIMD2<Float> { SIMD2(finite(Double(drift.x) * seconds), finite(Double(drift.y) * seconds)) }
        var scatter = placement(in: size).record(at: time, travel: drifted(time), zoom: flight.isFinite && flight != 0 ? flight * time : nil, stream: Self.self, masks: masks)
        let stated = SIMD2(abs(finite(radiusVariationStops)), abs(finite(brightnessVariationStops)))
        scatter.elements.variation = pointwiseMax(scatter.elements.variation, stated)
        scatter.elements.separation = positionJitter.map { jitter in (1 - bounded(jitter, 0...1)) * scatter.elements.spacing } ?? scatter.elements.separation
        let haloShare = bounded(halo, 0...1)
        let light = StarParameters(
            population: PopulationParameters(elements: scatter.elements, clusters: clusters?.record(in: size, at: time).elements ?? .init(), cluster: clusters?.shape ?? .init()), instrument: .init(),
            streak: drifted(exposure), zenith: .init(x: 0, y: finite(view.radians), z: finite(zenith.radians)),
            extinction: .init(x: bounded(Double(airOpacity.x)), y: bounded(Double(airOpacity.y)), z: bounded(Double(airOpacity.z))), flight: finite(flight * exposure), instrumentRadius: 0,
            halo: haloShare, haloRadius: bounded(haloRadius), haloFalloff: bounded(haloFalloff, 1.01...8), spikes: bounded(spikes, 0...(1 - haloShare)), spikeLength: bounded(rayLength),
            spikeWidth: bounded(rayWidth, .ulpOfOne...Float.greatestFiniteMagnitude), spikeCount: Float(min(max(0, points), 64)), spikeAngle: finite(rotation.radians.remainder(dividingBy: 2 * .pi)),
            twinkle: abs(finite(twinkle)), twinkleRate: abs(finite(rate)), twinkleColor: bounded(twinkleColor, 0...1), shutter: Float(exposure),
            floor: bounded(floor, .leastNormalMagnitude...Float.greatestFiniteMagnitude), crowding: bounded(crowding))
        let side = max(1, pixels.min())
        let sky = StarfieldLayer(
            stars: light, frame: PackedFloat3x2(rows: (SIMD2(1 / side, 0), SIMD2(0, 1 / side), -pixels / (2 * side))),
            within: PackedFloat3x2(rows: (SIMD2(1 / max(1, pixels.x), 0), SIMD2(0, 1 / max(1, pixels.y)), .zero)), starColorCount: UInt32(colors - 1),
            nebula: .field(octaves: Double(bounded(cloudOctaves, 1...Float.greatestFiniteMagnitude)), scale: CGFloat(finite(Double(cloudSize)))), nebulaDensity: bounded(cloudCover, 0...1),
            nebulaGain: nebula.map { stops in finite(exp2(stops)) } ?? 0, dust: bounded(dust), dimming: bounded(dimming, 0...1), dustBand: dustRange, extinction: extinction,
            nebulaPower: bounded(nebulaPower), densityAlignment: (bounded(nebulaAlignment, 0...1), bounded(dustAlignment, 0...1)))
        return (scatter, sky)
    }

    public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        let colors = colors(in: context)
        let drawn = record(in: size, pixels: SIMD2(Float(size.width), Float(size.height)), context: context, masks: (false, false, false), colors: colors.count)
        let record = StarfieldUniforms(
            density: drawn.scatter.density, size: drawn.scatter.size, gain: drawn.scatter.gain, attractor: drawn.scatter.attractor, sky: drawn.sky, colors: UInt32(colors.count))
        return EffectDraw(ProceduralFunction.starfield, record, colors: colors, images: stars.pictures(in: size), reach: stars.needsLight ? size : .zero)
    }

    private func placement(in size: CGSize) -> Scatter {
        expectedCount.map { count in
            let aspect = Double(max(size.width, size.height) / max(min(size.width, size.height), .leastNormalMagnitude))
            let strata = (4 - exp2(2 - 2 * Double(stars.effectiveLevels))) / 3
            let depth = (0..<min(max(stars.layers, 1), 16)).reduce(0.0) { total, layer in total + exp2(2 * Double(layer) * log2(max(1, stars.recession))) }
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
        let pictures = stars.pictures(in: context.size(of: destination))
        try RenderingError.require(pictures.dropFirst().allSatisfy { $0 == pictures.first }, .requiredInput)
        func covering(_ control: Varying) -> (any MTLTexture)? { control.follows?.readsPicture == true ? image : nil }
        try encode(
            source: source, destination: destination, context: context, session: session, into: &graph, densityCoverage: covering(stars.density), sizeCoverage: covering(stars.size),
            brightnessCoverage: covering(stars.brightness))
    }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context: EffectContext, session: ComputeEffectSession, into graph: inout PassGraph, densityCoverage: (any MTLTexture)? = nil,
        sizeCoverage: (any MTLTexture)? = nil, brightnessCoverage: (any MTLTexture)? = nil
    ) throws(RenderingError) {
        let inputs = [densityCoverage, sizeCoverage, brightnessCoverage]
        let controls = [stars.density, stars.size, stars.brightness]
        try RenderingError.require(zip(controls, inputs).allSatisfy { control, input in control.follows?.readsPicture != true || input != nil }, .requiredInput)
        try RenderingError.require(zip(controls, inputs).allSatisfy { control, input in input == nil || control.follows == nil || control.follows?.readsPicture == true }, .parameters)
        try destination.requireExtent(of: [source])
        let colors = colors(in: context)
        let masks = (density: densityCoverage != nil, size: sizeCoverage != nil, gain: brightnessCoverage != nil)
        let drawn = record(in: context.size(of: destination), pixels: SIMD2(Float(source.width), Float(source.height)), context: context, masks: masks, colors: colors.count)
        let baked = try GeneratedLayer.coverages(of: drawn.scatter, pictures: inputs.compactMap(\.self).first, like: source, context: context, session: session, graph: &graph)
        let table = try GeneratedLayer.table(colors, in: context, for: source.pixelFormat, on: graph.commandQueue.device)
        try GeneratedLayer.encode(Self.self, over: source, into: destination, context: context, session: session, graph: &graph) { layer throws(RenderingError) in
            try drawn.sky.passes(
                coloring: table,
                attaching: [
                    (\.stars.population.elements.density.coverage, densityCoverage ?? baked[0]), (\.stars.population.elements.size.coverage, sizeCoverage ?? baked[1]),
                    (\.stars.population.elements.gain.coverage, brightnessCoverage ?? baked[2]), (\.stars.population.elements.attractor.coverage, baked[3])
                ], into: layer)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Scatter {
    public static func magnitudes(_ range: ClosedRange<Double>, slope: Double = 0.5, reference: Double = 3) -> Self {
        let decades = 0.4
        let stops = decades * log2(10.0)
        let rise = 2 * decades / slope
        let levels = Int((stops * (range.upperBound - range.lowerBound) / rise).rounded(.up))
        return Self(spacing: 1, size: 0.0007, brightness: Varying(stops * (reference - range.upperBound)), levels: max(1, levels), rise: rise)
    }
}

extension ClusterParameters {
    public static let globular = Self(core: 0.08, falloff: 1.1, flattening: 0, segregation: 0.15, knots: 0, knotRadius: 0.2, edge: 0.35, knotCount: 0)
    public static let open = Self(core: 0.4, falloff: 1, flattening: 0.4, segregation: 0, knots: 0.35, knotRadius: 0.22, edge: 0.5, knotCount: 4)
}

extension ClusterParameters: @retroactive Equatable { public static func == (left: Self, right: Self) -> Bool { left.isIdentical(to: right) } }

extension SurfaceEffect where Self == Starfield {
    public static var starfield: Self { Self() }
    public static var starCluster: Self {
        Self(stars: Scatter(spacing: 1.0 / 165, size: 0.001, density: Varying(1, follows: .clusters(), least: 0.05), brightness: -5.5, levels: 7, growth: 0.12, rise: 1.3))
    }
    public static var starFlight: Self { Self(flight: 0.7, shutter: 0.08) }
    public static var nakedEye: Self { Self(stars: .magnitudes(-1.5...6.5), expectedCount: 1350, halo: 0.1, haloRadius: 0.0016, view: .degrees(60)) }
    public static var globularCluster: Self {
        Self(stars: .magnitudes(0...7, slope: 0.36), expectedCount: 700, clusters: .at(.center, radius: 0.8, members: 60_000), halo: 0.08, view: .degrees(0.3))
    }
}
