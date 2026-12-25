public import CoreGraphics
internal import EffectsLayout
internal import Interface
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

extension FieldEffect {
    public struct Starfield: Equatable, Sendable {
        public struct Clustering: Equatable, Sendable {
            public var places: Scatter
            public var members: Double
            public var place: UnitPoint?
            public var radii: DistributionParameters?
            public var richness: DistributionParameters?
            public var shape: ClusterParameters

            public init(_ places: Scatter, members: Double, radii: DistributionParameters? = nil, richness: DistributionParameters? = nil, shape: ClusterParameters = .init(core: 0.2)) {
                self.places = places
                self.members = members
                self.radii = radii
                self.richness = richness
                self.shape = shape
            }

            public static func at(_ place: UnitPoint, radius: Double, members: Double, shape: ClusterParameters = .globular) -> Self {
                var cluster = Self(Scatter(spacing: 16 * max(1, radius), size: Varying(radius), density: 1, evenness: 1), members: members, shape: shape)
                cluster.place = place
                return cluster
            }

            fileprivate func record(in size: CGSize, at time: Double) -> ScatterRecord {
                let side = Double(max(min(size.width, size.height), 1))
                let half = places.spacing / 2
                let offset = place.map { SIMD2(Float(Double($0.x - 0.5) * Double(size.width) / side - half), Float(Double($0.y - 0.5) * Double(size.height) / side - half)) }
                var record = places.record(at: time, travel: offset ?? .zero, stream: Self.self)
                record.elements.gain.value *= Float(members)
                record.elements.sizeSpread = radii ?? record.elements.sizeSpread
                record.elements.gainSpread = richness ?? record.elements.gainSpread
                return record
            }
        }

        public static let nakedEye = Self(stars: .magnitudes(-1.5...6.5)) {
            $0.expectedCount = 1350
            $0.view = .degrees(60)
            $0.halo = 0.1
            $0.haloRadius = 0.0016
        }

        public static let globular = Self(stars: .magnitudes(0...7, slope: 0.36)) {
            $0.expectedCount = 700
            $0.clusters = .at(.center, radius: 0.8, members: 60_000)
            $0.view = .degrees(0.3)
            $0.halo = 0.08
        }

        public var stars: Scatter
        public var expectedCount: Int?
        public var positionJitter: Double?
        public var sizes: DistributionParameters?
        public var lights: DistributionParameters?
        public var sizeVariation: Double = 0
        public var brightnessVariation: Double = 0
        public var clusters: Clustering?
        public var layers: Int = 1
        public var recession: Double = 1.6

        public var drift: SIMD2<Float> = .zero
        public var flight: Double
        public var shutter: Double

        public var twinkle: Double = 0
        public var twinkleRate: Double = 3
        public var twinkleColor: Double = 0.3
        public var halo: Double = 0.02
        public var haloRadius: Double = 0.0018
        public var haloFalloff: Double = 1.5
        public var spikes: Double = 0
        public var spikeLength: Double = 0.006
        public var spikeWidth: Double = 1
        public var spikeCount: Int = 4
        public var spikeAngle: Angle = .zero
        public var floor: Double = 1e-4
        public var crowding: Double = 4

        public var view: Angle = .degrees(40)
        public var zenith: Angle = .zero
        public var airOpacity: SIMD3<Float> = .zero

        public var palette: [Color] = [Color(red: 0.75, green: 0.86, blue: 1), Color(red: 1, green: 0.76, blue: 0.52)]
        public var warmShare: Double = 0.25
        public var nebula: Double?
        public var nebulaColor: Color?
        public var cloudSize: CGFloat = 0.3
        public var cloudOctaves: Double = 5
        public var cloudCover: Double = 0.7
        public var dust: Double = 0
        public var dustRange: ClosedRange<Float> = 0.42...0.68
        public var extinction: SIMD3<Float> = SIMD3(0.8, 1, 1.3)
        public var coverageScale: CGFloat?

        public init(
            stars: Scatter = Scatter(spacing: 1.0 / 130, size: 0.0009, brightness: -5.8, levels: 8, growth: 0.12, rise: 4.0 / 3), flight: Double = 0, shutter: Double = 0,
            _ configure: (inout Self) -> Void = { _ in }
        ) {
            self.stars = stars
            self.flight = flight
            self.shutter = shutter
            configure(&self)
        }

        var drivers: EffectDriver {
            stars.drivers.union(clusters?.places.drivers ?? []).union(drift != .zero || flight != 0 || (twinkle != 0 && twinkleRate != 0) ? .clock : [])
        }

        // --- [DRAWING]

        private func fitted(in size: CGSize) -> Scatter {
            expectedCount.map { count in
                let aspect = Double(max(size.width, size.height) / min(size.width, size.height))
                let strata = (4 - exp2(2 - 2 * Double(stars.effectiveLevels))) / 3
                let depth = (0..<min(max(layers, 1), 16)).reduce(0.0) { $0 + exp2(2 * Double($1) * log2(max(1, recession))) }
                let held = min(max(stars.density.value, 0), 1) * strata * depth * aspect / (stars.effectiveSpacing * stars.effectiveSpacing)
                let share = Double(max(0, count)) / held
                var fitted = stars
                fitted.density.value *= share.isFinite ? min(share, 1) : 1
                fitted.spacing /= share.isFinite ? max(share, 1).squareRoot() : 1
                return fitted
            } ?? stars
        }

        func draw(in size: CGSize, context: EffectContext, masks: (density: Bool, size: Bool, gain: Bool)? = nil) -> EffectDraw {
            func finite(_ value: Double) -> Float { Float(value).isFinite ? Float(value) : 0 }
            func bounded(_ value: Double, _ range: ClosedRange<Float> = 0...Float.greatestFiniteMagnitude) -> Float { min(max(finite(value), range.lowerBound), range.upperBound) }
            func depths(_ value: SIMD3<Float>) -> SIMD3<Float> { SIMD3<Float>.zero.replacing(with: value, where: (value .> 0) .& (value .< .infinity)) }
            func drifted(_ seconds: Double) -> SIMD2<Float> { SIMD2(finite(Double(drift.x) * seconds), finite(Double(drift.y) * seconds)) }
            let time = context.time.isFinite ? context.time : 0
            let exposure = Double(bounded(shutter))
            let masked = stars.density.follows != nil || masks?.density == true
            let members = clusters?.record(in: size, at: time)
            var field = fitted(in: size).record(
                at: time, travel: drifted(time), zoom: flight.isFinite && flight != 0 ? flight * time : nil, stream: Self.self, masks: masks ?? (false, false, false))
            field.density = masked ? field.density : members?.density ?? field.density
            field.elements.variation = SIMD2(abs(finite(sizeVariation)), abs(finite(brightnessVariation)))
            field.elements.separation = positionJitter.map { (1 - bounded($0, 0...1)) * field.elements.spacing } ?? field.elements.separation
            field.elements.sizeSpread = sizes ?? field.elements.sizeSpread
            field.elements.gainSpread = lights ?? field.elements.gainSpread
            field.elements.layers = UInt32(min(max(layers, 1), 16))
            field.elements.recession = bounded(recession, 1...Float.greatestFiniteMagnitude)
            let air = depths(airOpacity)
            let haloShare = bounded(halo, 0...1)
            let light = StarParameters(
                population: PopulationParameters(elements: field.elements, clusters: members?.elements ?? .init(), cluster: clusters?.shape ?? .init()), instrument: .init(), streak: drifted(exposure),
                zenith: PackedFloat3(x: 0, y: finite(view.radians), z: finite(zenith.radians)), extinction: PackedFloat3(x: air.x, y: air.y, z: air.z), flight: finite(flight * exposure),
                instrumentRadius: 0, halo: haloShare, haloRadius: bounded(haloRadius), haloFalloff: bounded(haloFalloff, 1.01...8), spikes: bounded(spikes, 0...(1 - haloShare)),
                spikeLength: bounded(spikeLength), spikeWidth: bounded(spikeWidth, .ulpOfOne...Float.greatestFiniteMagnitude), spikeCount: Float(min(max(0, spikeCount), 64)),
                spikeAngle: finite(spikeAngle.radians.remainder(dividingBy: 2 * .pi)), twinkle: abs(finite(twinkle)), twinkleRate: abs(finite(twinkleRate)), twinkleColor: bounded(twinkleColor, 0...1),
                shutter: Float(exposure), floor: bounded(floor, .leastNormalMagnitude...Float.greatestFiniteMagnitude), crowding: bounded(crowding))
            let colors = (palette.isEmpty ? [.white] : palette).map { context.resolveRGBA($0) }
            let record = StarfieldRecord(
                stars: field, light: light, clouds: .field(octaves: Double(bounded(cloudOctaves, 1...Float.greatestFiniteMagnitude)), scale: CGFloat(finite(Double(cloudSize)))),
                nebula: nebula.map { finite(exp2($0)) } ?? 0, density: bounded(cloudCover, 0...1), dust: bounded(dust), warm: bounded(warmShare, 0...1),
                margin: field.elements.spacing * exp2(Float(field.elements.levels) + Float(field.elements.flying)), extinction: depths(extinction),
                dustRange: SIMD2(bounded(Double(dustRange.lowerBound), 0...1), bounded(Double(dustRange.upperBound), 0...1)), paletteCount: UInt32(colors.count))
            return EffectDraw(
                ProceduralFunction.starfield, record, colors: colors + [context.resolveColor(nebulaColor, fallback: \.accent)], images: masks == nil ? stars.pictures : [],
                reach: stars.needsLight ? size : .zero)
        }

        // --- [ENCODING]

        public func encode(
            source: any MTLTexture, destination: any MTLTexture, context: EffectContext, session: ComputeEffectSession, into graph: inout PassGraph, densityCoverage: (any MTLTexture)? = nil,
            sizeCoverage: (any MTLTexture)? = nil, brightnessCoverage: (any MTLTexture)? = nil
        ) throws(RenderingError) {
            let inputs = [densityCoverage, sizeCoverage, brightnessCoverage]
            let controls = [stars.density, stars.size, stars.brightness]
            try RenderingError.require(zip(controls, inputs).allSatisfy { control, input in control.follows?.picture == nil || input != nil }, .requiredInput)
            let textures = inputs.compactMap(\.self)
            try RenderingError.require(zip(controls, inputs).allSatisfy { control, input in input == nil || control.follows == nil || control.follows?.picture != nil }, .parameters)
            try destination.validateWrite(inputs: [source] + textures, device: graph.commandQueue.device, matchingSize: false)
            try RenderingError.require(source.width == destination.width && source.height == destination.height, .matchingExtent)
            let inputEncoding = context.destination.stored(in: source.pixelFormat)
            let effectEncoding = context.destination.stored(in: destination.pixelFormat)
            func convertedSource() throws(RenderingError) -> any MTLTexture {
                let normalized = try session.resources(of: Self.self, for: (source.width, source.height), in: graph) { allocator throws(RenderingError) in
                    try allocator.texture(width: source.width, height: source.height, pixelFormat: .rgba16Float, label: "Effects.StarfieldSource")
                }
                let color = ImagePresentation.ColorMapping(from: .init(space: context.destination), to: .init(space: effectEncoding))
                try graph.encode(ImagePresentation.copy(source, into: normalized, color: color))
                return normalized
            }
            let working = inputEncoding == effectEncoding ? source : try convertedSource()
            let draw = draw(in: context.size(of: destination), context: context, masks: (densityCoverage != nil, sizeCoverage != nil, brightnessCoverage != nil))
            let scale = coverageScale.flatMap { $0.isFinite && $0 > 0 ? min($0, 1) : nil }
            let shared = textures.first.flatMap { first in textures.dropFirst().allSatisfy { $0 === first } ? first : nil }
            let map: (any MTLTexture)? =
                switch (scale, shared, textures.isEmpty) {
                case (nil, .some, _), (nil, _, true): nil
                default:
                    try session.resources(of: StarfieldRecord.self, for: (destination.width, destination.height, scale), in: graph) { allocator throws(RenderingError) in
                        func extent(_ pixels: Int) -> Int { max(1, Int((CGFloat(pixels) * (scale ?? 1)).rounded(.up))) }
                        return try allocator.texture(width: extent(destination.width), height: extent(destination.height), pixelFormat: .rgba16Float, label: "Effects.StarfieldCoverage")
                    }
                }
            try map.map { baked throws(RenderingError) in
                let frame = EffectFrameRecord(context, in: destination.pixelFormat, size: draw.record.count)
                let buffers: [Pass.Argument] = [.value(frame), .bytes(Array(draw.record), accesses: [])]
                try EffectLibrary.encode([EffectLibrary.pass("starfield_coverage", textures: [baked, working] + inputs.map { $0 ?? working }, buffers: buffers)], into: &graph)
            }
            try draw.encode(source: working, destination: destination, context: context, into: &graph, image: map ?? shared, constants: [0: .bool(map != nil)])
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
    public static let globular = Self(core: 0.08, falloff: 1.1, edge: 0.35, segregation: 0.15)
    public static let open = Self(core: 0.4, falloff: 1, edge: 0.5, flattening: 0.4, knots: 0.35, knotRadius: 0.22, knotCount: 4)
    public static let clump = Self(core: 0.3, edge: 0.2)

    public init(
        core: Float, falloff: Float = 2, edge: Float = 0.25, flattening: Float = 0, segregation: Float = 0, knots: Float = 0, knotRadius: Float = 0.2, knotCount: UInt32 = 0
    ) { self.init(core: core, falloff: falloff, flattening: flattening, segregation: segregation, knots: knots, knotRadius: knotRadius, edge: edge, knotCount: knotCount) }
}

internal func identical<Value: BitwiseCopyable>(_ left: Value, _ right: Value) -> Bool {
    withUnsafeBytes(of: left) { left in withUnsafeBytes(of: right) { right in unsafe left.elementsEqual(right) } }
}

extension DistributionParameters: @retroactive Equatable {
    public static func == (left: Self, right: Self) -> Bool { identical(left, right) }
}

extension ClusterParameters: @retroactive Equatable {
    public static func == (left: Self, right: Self) -> Bool { identical(left, right) }
}
