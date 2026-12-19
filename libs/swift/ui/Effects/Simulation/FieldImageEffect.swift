internal import Algorithms
public import CoreGraphics
public import EffectsLayout
internal import Interface
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum FieldImageEffect: ComputeEffect {
    case signedDistance(alphaThreshold: Float = 0.5)
    case radiance(baseInterval: Float = 4, probeSpacing: Int = 2, maximumLevels: Int = 6, falloff: Float = 0)

    // --- [ENCODING]

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context _: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        switch self {
        case .signedDistance(let threshold) where threshold.isFinite: try distance(threshold: min(max(0, threshold), 1), mask: source, output: destination, session: session, into: &graph)
        case .radiance(let interval, let spacing, let count, let falloff) where interval.isFinite && interval > 0 && spacing > 0 && count > 0 && falloff.isFinite && falloff >= 0:
            try radiance(interval: interval, spacing: spacing, levelLimit: count, falloff: falloff, scene: source, output: destination, session: session, into: &graph)
        case .signedDistance, .radiance: throw .init(.unmet(.parameters))
        }
    }

    // --- [DISTANCE]

    private func distance(threshold: Float, mask: any MTLTexture, output: any MTLTexture, session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError) {
        try output.validateField(inputs: [mask], device: session.device, formats: [.r16Float, .r32Float, .rg16Float, .rg32Float, .rgba16Float, .rgba32Float])
        let (field, passes) = try Self.distanceSeeds(from: mask, threshold: threshold, session: session, in: graph)
        let resolve = EffectLibrary.pass("field_jump_flood_resolve", textures: [output, field])
        try EffectLibrary.encode(passes + [resolve], into: &graph)
    }

    fileprivate static func distanceSeeds(
        from mask: any MTLTexture, threshold: Float, session: ComputeEffectSession, in graph: borrowing PassGraph, reach: Int? = nil
    ) throws(RenderingError) -> (labels: any MTLTexture, passes: [Pass]) {
        try RenderingError.require(mask.width <= Int(Int16.max) && mask.height <= Int(Int16.max), .parameters)
        let (seedTarget, flood, field) = try EffectLibrary.jumpFlood(width: mask.width, height: mask.height, session: session, in: graph, reach: reach)
        let seed = EffectLibrary.pass("field_jump_flood_seed", textures: [seedTarget, mask], buffers: [.value(threshold), .value(mask.pixelFormat.defaultCoverageChannel)])
        return (field, [seed] + flood)
    }

    // --- [RADIANCE]

    private func radiance(
        interval: Float, spacing: Int, levelLimit: Int, falloff: Float, scene: any MTLTexture, output: any MTLTexture, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        try output.validateField(inputs: [scene], device: session.device, matchingSize: false)
        let baseProbes = SIMD2((scene.width - 1) / spacing + 1, (scene.height - 1) / spacing + 1)
        let atlasLevels = Int.bitWidth - min(baseProbes.x, baseProbes.y).leadingZeroBitCount
        let diagonal = hypot(Float(scene.width), Float(scene.height))
        let reaches = sequence(first: interval) { reach in 4 * reach + interval }.prefix(max(0, min(atlasLevels, levelLimit, 8) - 1))
        let coverageLevels = reaches.prefix { $0 < diagonal }.count + 1
        let longest = interval * Float(1 << (2 * (coverageLevels - 1)))
        let reductionBits = 2
        let occupancyTile = 1 << (4 * reductionBits)
        let occupancyPage = occupancyTile >> reductionBits
        let mipCount = occupancyPage.trailingZeroBitCount + 1
        let grid = longest >= Float(occupancyPage) && coverageLevels > 1 ? SIMD2((scene.width - 1) / occupancyTile + 1, (scene.height - 1) / occupancyTile + 1) : SIMD2<Int>.zero
        let wide = scene.device.supports32BitFloatFiltering && (scene.pixelFormat == .rgba32Float || output.pixelFormat == .rgba32Float)
        let format: MTLPixelFormat = wide ? .rgba32Float : .rgba16Float
        let (cascades, tiles) = try session.resources(of: Self.self, for: (baseProbes, coverageLevels, grid, format), in: graph) { allocator throws(RenderingError) in
            let maps = grid == .zero ? nil : try allocator.pyramid(width: grid.x * occupancyPage, height: grid.y * occupancyPage, pixelFormat: .r8Unorm, levels: mipCount)
            let probes = try (0..<coverageLevels).reversed().map { level throws(RenderingError) in
                let side = 2 << level
                let extent = SIMD2(side * max(1, baseProbes.x >> level), side * max(1, baseProbes.y >> level))
                return (level: UInt32(level), atlas: try allocator.texture(width: extent.x, height: extent.y, pixelFormat: format, label: "Radiance.\(level)"))
            }
            return (probes, maps)
        }
        let maps = tiles.map { [scene] + $0.levels.striding(by: reductionBits) } ?? []
        let occupancy = maps.adjacentPairs().enumerated().map { index, pair in
            EffectLibrary.pass("field_radiance_occupancy", textures: [pair.1, pair.0], buffers: [.value(index == 0 ? TextureChannel.alpha : .red)])
        }
        let passes = cascades.indices.map { index in
            let upper = cascades[..<index].last?.atlas
            return EffectLibrary.pass(
                "field_radiance_trace", textures: [cascades[index].atlas, scene, upper, cascades[index].level > 0 ? tiles?.texture : nil],
                buffers: [.value(cascades[index].level), .value(interval), .value(falloff)], constants: [0: .bool(upper != nil), 1: .bool(!wide)])
        }
        try EffectLibrary.encode(occupancy + passes + [EffectLibrary.pass("field_radiance_resolve", textures: [output, cascades[coverageLevels - 1].atlas])], into: &graph)
    }
}

public struct AlphaOutline: ComputeEffect, Equatable {
    private enum Function: String, EffectFunction {
        case outline = "alpha_outline"

        var usage: Shader.UsageType { .layerEffect }
    }

    private struct Frame: DrawnEffect {
        let outline: AlphaOutline
        let distance: Image
        let range: Float

        var drivers: EffectDriver { outline.drivers }
        var authoredColors: Set<Color> { outline.authoredColors }

        func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let record = outline.record(at: context.time, range: range)
            let reach = min(CGFloat(record.reach), CGFloat(range)) + context.pixelLength
            return EffectDraw(Function.outline, record, colors: [context.resolveColor(outline.color, fallback: \.accent)], images: [distance], reach: CGSize(width: reach, height: reach))
        }
    }

    public let width: Varying
    public let maxDistance: CGFloat
    public let position: StrokePosition
    public let alphaThreshold: Float
    public let color: Color?

    public init(width: Varying = 2, maxDistance: CGFloat = 8, position: StrokePosition = .outside, alphaThreshold: Float = 0.5, color: Color? = nil) {
        self.width = width
        self.maxDistance = maxDistance
        self.position = position
        self.alphaThreshold = alphaThreshold
        self.color = color
    }

    public var drivers: EffectDriver { width.follows?.drivers ?? [] }
    public var authoredColors: Set<Color> { Set([color].compactMap(\.self)) }

    public func frame(distance: Image, range: CGFloat) throws(RenderingError) -> some DrawnEffect {
        try validate()
        try RenderingError.require(Float(range).isFinite && Float(range) > 0, .parameters)
        try RenderingError.require(width.follows?.picture == nil, .parameters)
        return Frame(outline: self, distance: distance, range: Float(range))
    }

    // --- [ENCODING]

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) { try encode(source: source, destination: destination, context: context, budget: budget, widthImage: nil, session: session, into: &graph) }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, widthImage: (any MTLTexture)?, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        let device = graph.commandQueue.device
        try destination.validateWrite(inputs: [source, widthImage].compactMap(\.self), device: device, matchingSize: false)
        try RenderingError.require(source.width == destination.width && source.height == destination.height, .matchingExtent)
        try RenderingError.require((width.follows?.picture == nil) == (widthImage == nil), .requiredInput)
        try validate()
        let input = context.destination.stored(in: source.pixelFormat).displayEncoding
        let destinationSpace = context.destination.stored(in: destination.pixelFormat).linear
        let ink = EffectContext.convertLinearDisplayP3(context.resolveColor(color, fallback: \.accent), to: destinationSpace)
        let premultiplied = SIMD4(ink.x * ink.w, ink.y * ink.w, ink.z * ink.w, ink.w)
        let outline = record(at: context.time, range: 0)
        let frame = EffectFrameRecord(context, in: destination.pixelFormat, size: MemoryLayout<AlphaOutlineRecord>.size)
        try RenderingError.require(frame.pixel > 0 && frame.pixel.isFinite, .parameters)
        let reach = min(outline.reach, 0.5 * (1 + abs(outline.alignment)) * outline.width.value)
        let texels = Int(ceil(min(Float(max(source.width, source.height)), reach / frame.pixel + 1)))
        let active = reach > 0 && ink.w > 0 && isEnabled(context: context, budget: budget)
        let field = active ? try FieldImageEffect.distanceSeeds(from: source, threshold: alphaThreshold, session: session, in: graph, reach: texels) : nil
        let paint = EffectLibrary.pass(
            "alpha_outline_field", textures: [destination, source, field?.labels, widthImage], buffers: [.value(frame), .value(outline), .value(premultiplied), .value(input)])
        try EffectLibrary.encode((field?.passes ?? []) + [paint], into: &graph, label: "Alpha Outline")
    }

    private func validate() throws(RenderingError) {
        try RenderingError.require(
            Float(width.value).isFinite && width.value >= 0 && width.least.isFinite && Float(maxDistance).isFinite && maxDistance >= 0 && (0...1).contains(alphaThreshold), .parameters)
    }

    private func record(at time: Double, range: Float) -> AlphaOutlineRecord {
        let alignment: Float =
            switch position {
            case .inside: -1
            case .center: 0
            case .outside: 1
            }
        return AlphaOutlineRecord(width: width.record(at: time), reach: Float(maxDistance), alignment: alignment, range: range)
    }
}
