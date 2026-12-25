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
        public var stars: Scatter
        public var expectedCount: Int?
        public var positionJitter: Double?
        public var radiusVariationStops: Double
        public var brightnessVariationStops: Double
        public var drift: SIMD2<Float>
        public var flight: Double
        public var shutter: Double
        public var twinkle: Double = 0
        public var rate: Double = 3
        public var twinkleColor: Double = 0.3
        public var halo: Double = 0.02
        public var haloRadius: Double = 0.0018
        public var haloFalloff: Double = 1.5
        public var spikes: Double = 0
        public var spikeLength: Double = 0.006
        public var points: Int = 4
        public var rotation: Angle = .zero
        public var rayWidth: Double = 1
        public var sizes: DistributionParameters?
        public var lights: DistributionParameters?
        public var clusters: ScatterParameters?
        public var clusterShape: ClusterParameters = ClusterParameters(core: 0.2, falloff: 2, flattening: 0, segregation: 0, knots: 0, knotRadius: 0.2, edge: 0.25, knotCount: 0)
        public var layers: Int = 1
        public var recession: Double = 1.6
        public var view: Angle = .degrees(40)
        public var zenith: Angle = .zero
        public var airOpacity: SIMD3<Float> = .zero
        public var floor: Double = 1e-4
        public var crowding: Double = 4
        public var palette: [Color]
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
            stars: Scatter = Scatter(spacing: 1.0 / 130, size: 0.0009, brightness: -5.8, levels: 8, growth: 0.12, rise: 4.0 / 3), expectedCount: Int? = nil, positionJitter: Double? = nil,
            radiusVariationStops: Double = 0, brightnessVariationStops: Double = 0, drift: SIMD2<Float> = .zero, flight: Double = 0, shutter: Double = 0,
            palette: [Color] = [Color(red: 0.75, green: 0.86, blue: 1), Color(red: 1, green: 0.76, blue: 0.52)]
        ) {
            self.stars = stars
            self.expectedCount = expectedCount
            self.positionJitter = positionJitter
            self.radiusVariationStops = radiusVariationStops
            self.brightnessVariationStops = brightnessVariationStops
            self.drift = drift
            self.flight = flight
            self.shutter = shutter
            self.palette = palette
        }

        var drivers: EffectDriver { stars.drivers.union(drift != .zero || flight != 0 || (twinkle != 0 && rate != 0) ? .clock : []) }

        func draw(in size: CGSize, context: EffectContext, masks: (density: Bool, size: Bool, gain: Bool)? = nil) -> EffectDraw {
            func finite(_ value: Double) -> Float {
                let packed = Float(value)
                return packed.isFinite ? packed : 0
            }
            func unit(_ value: Double) -> Float { min(max(finite(value), 0), 1) }
            let time = context.time.isFinite ? context.time : 0
            let motion = SIMD2<Double>(drift)
            let travel = motion * time
            let exposure = max(0, Double(finite(shutter)))
            let streak = motion * exposure
            let glow = nebula.map { finite(exp2($0)) } ?? 0
            let dustBounds = SIMD2(unit(Double(dustRange.lowerBound)), unit(Double(dustRange.upperBound)))
            let placement = placement(in: size)
            var field = placement.record(
                at: time, travel: SIMD2(finite(travel.x), finite(travel.y)), zoom: flight.isFinite && flight != 0 ? flight * time : nil, stream: Self.self, masks: masks ?? (false, false, false))
            field.elements.variation = SIMD2(abs(finite(radiusVariationStops)), abs(finite(brightnessVariationStops)))
            field.elements.separation = positionJitter.map { (1 - unit($0)) * field.elements.spacing } ?? field.elements.separation
            field.elements.sizeSpread = sizes ?? field.elements.sizeSpread
            field.elements.gainSpread = lights ?? field.elements.gainSpread
            field.elements.layers = UInt32(min(max(layers, 1), 16))
            field.elements.recession = max(1, finite(recession))
            let colors = (palette.isEmpty ? [.white] : palette).map { context.resolveRGBA($0) }
            let clouds = NoiseSourceParameters.field(octaves: max(1, Double(finite(cloudOctaves))), scale: CGFloat(finite(Double(cloudSize))))
            let rotation = finite(rotation.radians.truncatingRemainder(dividingBy: 2 * .pi))
            let spectrum = SIMD3(max(0, finite(Double(extinction.x))), max(0, finite(Double(extinction.y))), max(0, finite(Double(extinction.z))))
            var light = StarParameters()
            light.population = PopulationParameters(elements: field.elements, clusters: clusters ?? .init(), cluster: clusterShape)
            light.streak = SIMD2(finite(streak.x), finite(streak.y))
            light.flight = finite(flight * exposure)
            light.zenith = PackedFloat3(x: 0, y: finite(view.radians), z: finite(zenith.radians))
            light.extinction = PackedFloat3(x: max(0, airOpacity.x), y: max(0, airOpacity.y), z: max(0, airOpacity.z))
            light.halo = unit(halo)
            light.haloRadius = max(0, finite(haloRadius))
            light.haloFalloff = max(1.01, finite(haloFalloff))
            light.spikes = min(unit(spikes), 1 - light.halo)
            light.spikeLength = max(0, finite(spikeLength))
            light.spikeWidth = max(.ulpOfOne, finite(rayWidth))
            light.spikeCount = Float(max(0, points))
            light.spikeAngle = rotation
            light.twinkle = abs(finite(twinkle))
            light.twinkleRate = abs(finite(rate))
            light.twinkleColor = unit(twinkleColor)
            light.shutter = Float(exposure)
            light.floor = max(.leastNormalMagnitude, finite(floor))
            light.crowding = max(0, finite(crowding))
            let record = StarfieldRecord(
                stars: field, light: light, clouds: clouds, nebula: glow, density: unit(cloudCover), dust: max(0, finite(dust)), warm: unit(warmShare),
                margin: field.elements.spacing * exp2(Float(field.elements.levels) + Float(field.elements.flying)), extinction: spectrum, dustRange: dustBounds, paletteCount: UInt32(colors.count))
            return EffectDraw(
                ProceduralFunction.starfield, record, colors: colors + [context.resolveColor(nebulaColor, fallback: \.accent)], images: masks == nil ? stars.pictures : [],
                reach: stars.needsLight ? size : .zero)
        }

        private func placement(in size: CGSize) -> Scatter {
            let side = min(size.width, size.height)
            switch expectedCount {
            case let count?:
                let area = side.isFinite && side > 0 ? max(size.width, size.height) / side : 0
                let bands = (1 - exp2(-2 * Double(stars.effectiveLevels))) / (1 - 0.25)
                let pitch = stars.effectiveSpacing
                let occupancy = area.isFinite && area > 0 ? Double(max(0, count)) * pitch * pitch / (area * bands) : 0
                var placement = stars
                placement.density.value = min(max(stars.density.value, 0), occupancy)
                return placement
            case nil: return stars
            }
        }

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

internal func identical<Value: BitwiseCopyable>(_ left: Value, _ right: Value) -> Bool {
    withUnsafeBytes(of: left) { left in withUnsafeBytes(of: right) { right in unsafe left.elementsEqual(right) } }
}

extension DistributionParameters: @retroactive Equatable {
    public static func == (left: Self, right: Self) -> Bool { identical(left, right) }
}

extension ScatterParameters: @retroactive Equatable {
    public static func == (left: Self, right: Self) -> Bool { identical(left, right) }
}

extension ClusterParameters: @retroactive Equatable {
    public static func == (left: Self, right: Self) -> Bool { identical(left, right) }
}
