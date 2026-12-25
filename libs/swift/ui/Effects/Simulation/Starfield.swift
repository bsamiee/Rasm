public import CoreGraphics
internal import EffectsLayout
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Starfield: DrawnEffect {
    public var stars: Scatter = Scatter(spacing: 1.0 / 130, size: 0.0009, brightness: -5.8, levels: 8, growth: 0.12, rise: 4.0 / 3)
    public var expectedCount: Int? = nil
    public var positionJitter: Double? = nil
    public var radiusVariationStops: Double = 0
    public var brightnessVariationStops: Double = 0
    public var drift: SIMD2<Float> = .zero
    public var flight: Double = 0
    public var shutter: Double = 0
    public var twinkle: Double = 0
    public var rate: Double = 3
    public var halo: Double = 0.02
    public var spikes: Double = 0
    public var points: Int = 4
    public var rotation: Angle = .zero
    public var rayWidth: Double = 1
    public var palette: [Color] = [Color(red: 0.75, green: 0.86, blue: 1), Color(red: 1, green: 0.76, blue: 0.52)]
    public var warmShare: Double = 0.25
    public var nebula: Double? = nil
    public var nebulaColor: Color? = nil
    public var cloudSize: CGFloat = 0.3
    public var cloudOctaves: Double = 5
    public var cloudCover: Double = 0.7
    public var dust: Double = 0
    public var dustRange: ClosedRange<Float> = 0.42...0.68
    public var extinction: SIMD3<Float> = SIMD3(0.8, 1, 1.3)
    public var coverageScale: CGFloat? = nil

    public var drivers: EffectDriver { stars.drivers.union(drift != .zero || flight != 0 || (twinkle != 0 && rate != 0) ? .clock : []) }

    public var authoredColors: Set<Color> { Set(palette + [nebulaColor].compactMap(\.self)) }

    public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw { draw(in: size, context: context, masks: nil) }

    private func draw(in size: CGSize, context: EffectContext, masks: (density: Bool, size: Bool, gain: Bool)?) -> EffectDraw {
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
        let field = placement.record(
            at: time, travel: SIMD2(finite(travel.x), finite(travel.y)), zoom: flight.isFinite && flight != 0 ? flight * time : nil, stream: .starfield, masks: masks ?? (false, false, false))
        let variation = SIMD2(abs(finite(radiusVariationStops)), abs(finite(brightnessVariationStops)))
        let colors = (palette.isEmpty ? [.white] : palette).map { context.resolveRGBA($0) }
        let clouds = NoiseSourceParameters.field(octaves: max(1, Double(finite(cloudOctaves))), scale: CGFloat(finite(Double(cloudSize))))
        let rotation = finite(rotation.radians.truncatingRemainder(dividingBy: 2 * .pi))
        let spectrum = SIMD3(max(0, finite(Double(extinction.x))), max(0, finite(Double(extinction.y))), max(0, finite(Double(extinction.z))))
        let record = StarfieldRecord(
            stars: field, clouds: clouds, streak: SIMD2(finite(streak.x), finite(streak.y)), flight: finite(flight * exposure), halo: max(0, finite(halo)), spikes: max(0, finite(spikes)),
            points: Float(max(0, points)), twinkle: finite(twinkle), rate: finite(rate), nebula: glow, density: unit(cloudCover), dust: max(0, finite(dust)), warm: unit(warmShare),
            variation: variation, jitter: unit(positionJitter ?? 1 - Double(field.elements.evenness)), rotation: rotation, rayWidth: max(0, finite(rayWidth)),
            margin: field.elements.spacing * exp2(Float(field.elements.levels) + Float(field.elements.flying)), extinction: spectrum, dustRange: dustBounds, paletteCount: UInt32(colors.count))
        return EffectDraw(
            ProceduralFunction.starfield, record, colors: colors + [context.resolveColor(nebulaColor, fallback: \.accent)], images: masks == nil ? stars.pictures(in: size) : [],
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
        let textures = inputs.compactMap(\.self)
        try RenderingError.require(zip(controls, inputs).allSatisfy { control, input in input == nil || control.follows == nil || control.follows?.readsPicture == true }, .parameters)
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == Starfield {
    public static var starfield: Self { Self() }
    public static var starCluster: Self {
        Self(stars: Scatter(spacing: 1.0 / 165, size: 0.001, density: Varying(1, follows: .clusters(), least: 0.05), brightness: -5.5, levels: 7, growth: 0.12, rise: 1.3))
    }
    public static var starFlight: Self { Self(flight: 0.7, shutter: 0.08) }
}
