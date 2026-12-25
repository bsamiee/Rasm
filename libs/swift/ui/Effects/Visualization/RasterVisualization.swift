internal import Algorithms
internal import EffectsLayout
internal import Foundation
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct VisualizationRamp: Sendable {
    public let stops: [SIMD4<Float>]

    public init(_ stops: [SIMD4<Float>]) {
        precondition(!stops.isEmpty && stops.count <= Int(UInt32.max) && stops.allSatisfy { color in color.indices.allSatisfy { color[$0].isFinite } && 0...1 ~= color.w })
        self.stops = stops
    }

    internal var count: UInt32 { UInt32(stops.count) }
}

public struct SpectrogramRing: Sendable {
    public enum Input: Sendable {
        case amplitude
        case decibels
    }

    public enum FrequencyAxis: Sendable {
        case linear(ClosedRange<Float>)
        case logarithmic(ClosedRange<Float>)
    }

    public let texture: any MTLTexture
    public let head: Int
    public let populatedColumns: Int

    public init(device: any MTLDevice, timeColumns: Int, frequencyBins: Int) throws(RenderingError) {
        try RenderingError.require(timeColumns > 0 && frequencyBins > 0, .parameters)
        let ring = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: timeColumns, height: frequencyBins, mipmapped: false)
        ring.storageMode = .private
        ring.usage = [.shaderRead, .shaderWrite]
        texture = try device.texture(ring, label: "Spectrogram")
        head = 0
        populatedColumns = 0
    }

    private init(texture: any MTLTexture, head: Int, populatedColumns: Int) {
        self.texture = texture
        self.head = head
        self.populatedColumns = populatedColumns
    }

    public func appending(_ levels: any MTLBuffer, encoding: Input, offset: Int = 0) throws(RenderingError) -> (next: Self, pass: Pass) {
        let bins = texture.height
        try RenderingError.require(levels.device === texture.device, .sameDevice)
        try RenderingError.require(offset >= 0 && offset.isMultiple(of: MemoryLayout<Float>.alignment) && offset <= levels.length - bins * MemoryLayout<Float>.stride, .parameters)
        let pass = EffectLibrary.pass(
            "spectrogram_append", textures: [texture], buffers: [.buffer(levels, offset: offset), .value(SpectrogramColumnRecord(column: UInt32(head), decibels: encoding == .decibels ? 1 : 0))], grid: .threads(RasterVisualization.grid(bins)))
        return (Self(texture: texture, head: (head + 1) % texture.width, populatedColumns: min(populatedColumns + 1, texture.width)), pass)
    }

    public func resolve(into target: any MTLTexture, decibels domain: ClosedRange<Float>, frequencies: FrequencyAxis, ramp: VisualizationRamp) throws(RenderingError) -> Pass {
        try target.validateWrite(inputs: [texture], matchingSize: false)
        let scale = try RasterVisualization.scale(domain)
        let (low, high, logarithmic): (Float, Float, UInt32) =
            switch frequencies {
            case .linear(let bins): (max(0, bins.lowerBound), max(0, bins.upperBound), 0)
            case .logarithmic(let bins): (log2(max(1, bins.lowerBound)), log2(max(1, bins.upperBound)), 1)
            }
        try RenderingError.require(low.isFinite && high.isFinite, .parameters)
        return EffectLibrary.pass(
            "spectrogram_resolve", textures: [target, texture],
            buffers: [
                .value(
                    SpectrogramRecord(
                        lowest: scale.x, span: scale.y, firstBin: low, lastBin: high, head: UInt32(head), populated: UInt32(populatedColumns), logarithmic: logarithmic, colors: ramp.count)),
                .array(ramp.stops, accesses: [])
            ])
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum RasterVisualization: Sendable {
    public enum Axis: Sendable {
        case horizontal
        case vertical
    }

    public enum Comparison: Equatable, Sendable {
        case split(location: Float, along: Axis)
        case blink(showSecond: Bool)
        case perceptual(tolerance: Float, gain: Float, alignmentRadius: UInt8)
        case signedLightness(tolerance: Float, gain: Float, alignmentRadius: UInt8)

        internal func record(alignment: PackedFloat3x2, colors: UInt32) throws(RenderingError) -> ImageComparisonRecord {
            let most = Int(shader_comparison_most_reach)
            let difference = { (mode: ComparisonMode, tolerance: Float, gain: Float, reach: UInt8) throws(RenderingError) -> ImageComparisonRecord in
                try RenderingError.require(Int(reach) <= most, .capacity(Int(reach), limit: most))
                return ImageComparisonRecord(alignment: alignment, mode: mode, vertical: 0, divider: 0, tolerance: max(0, tolerance), gain: max(0, gain), reach: UInt32(reach), colors: colors)
            }
            let divided = { (divider: Float, axis: Axis) in
                ImageComparisonRecord(alignment: alignment, mode: .split, vertical: axis == .vertical ? 1 : 0, divider: divider, tolerance: 0, gain: 0, reach: 0, colors: colors)
            }
            return switch self {
            case .split(let divider, let axis): divided(RasterVisualization.unit(divider), axis)
            case .blink(let second): divided(second ? -1 : 2, .horizontal)
            case .perceptual(let tolerance, let gain, let reach): try difference(.perceptual, tolerance, gain, reach)
            case .signedLightness(let tolerance, let gain, let reach): try difference(.signedLightness, tolerance, gain, reach)
            }
        }
    }

    public struct TerrainLight: Sendable {
        public let toward: SIMD3<Float>
        public let weight: Float

        public init(toward: SIMD3<Float>, weight: Float = 1) {
            let peak = simd_reduce_max(simd_abs(toward))
            precondition(toward.indices.allSatisfy { toward[$0].isFinite } && peak > 0 && weight.isFinite && weight >= 0)
            self.toward = simd_precise_normalize(toward / peak)
            self.weight = weight
        }
    }

    public enum Direction: Sendable {
        case vectors
        case axes
    }

    public static func compare(
        _ reference: any MTLTexture, with candidate: any MTLTexture, into target: any MTLTexture, mode: Comparison, ramp: VisualizationRamp, alignment: simd_float3x3 = matrix_identity_float3x3
    ) throws(RenderingError) -> [Pass] {
        try target.validateWrite(inputs: [reference, candidate], matchingSize: false)
        let columns = PackedFloat3x2(rows: (SIMD2(alignment[0].x, alignment[0].y), SIMD2(alignment[1].x, alignment[1].y), SIMD2(alignment[2].x, alignment[2].y)))
        let record = try mode.record(alignment: columns, colors: ramp.count)
        let compared = { (first: any MTLTexture, second: any MTLTexture) in
            EffectLibrary.pass("image_compare", textures: [target, first, second], buffers: [.value(record), .array(ramp.stops, accesses: [])])
        }
        let perceived = { (picture: any MTLTexture) throws(RenderingError) in
            let output = try scratch(on: target.device, .rgba16Float, width: picture.width, height: picture.height, label: "ComparedOklab")
            return (texture: output, pass: EffectLibrary.pass("image_oklab", textures: [output, picture]))
        }
        switch record.mode {
        case .split: return [compared(reference, candidate)]
        case .perceptual, .signedLightness:
            let first = try perceived(reference)
            let second = try perceived(candidate)
            return [first.pass, second.pass, compared(first.texture, second.texture)]
        }
    }

    public static func heatCells(
        _ values: any MTLTexture, into target: any MTLTexture, domain: ClosedRange<Float>, ramp: VisualizationRamp, gap: Float = 0, cornerRadius: Float = 0, smoothing: Float = 0, levels: UInt16 = 0,
        missing: SIMD4<Float> = .zero, hatch: SIMD4<Float> = .zero, hatchPitch: Float = 8, hatchAngle: Float = .pi / 4, hatchWidth: Float = 2, hatchPhase: Float = 0
    ) throws(RenderingError) -> Pass {
        try target.validateWrite(inputs: [values], matchingSize: false)
        let scale = try Self.scale(domain)
        let config = HeatCellsRecord(
            missing: missing, hatch: hatch, domain: scale, gap: max(0, gap), cornerRadius: max(0, cornerRadius), smoothing: unit(smoothing), levels: UInt32(levels), hatchPitch: max(1, hatchPitch),
            hatchAngle: hatchAngle.isFinite ? hatchAngle.truncatingRemainder(dividingBy: 2 * .pi) : 0, hatchWidth: hatchWidth.isFinite ? max(0, hatchWidth) : 0,
            hatchPhase: hatchPhase.isFinite ? hatchPhase.truncatingRemainder(dividingBy: 1) : 0, colors: ramp.count)
        return EffectLibrary.pass("heat_cells", textures: [target, values], buffers: [.value(config), .array(ramp.stops, accesses: [])])
    }

    public static func hillshade(
        _ terrain: any MTLTexture, into target: any MTLTexture, cellSize: SIMD2<Float>, exaggeration: Float, lights: [TerrainLight], ramp: VisualizationRamp, ambient: Float = 0.25, strength: Float = 1,
        aspectWeight: Float = 0.25
    ) throws(RenderingError) -> Pass {
        try target.validateWrite(inputs: [terrain], matchingSize: false)
        try RenderingError.require(cellSize.x.isFinite && cellSize.y.isFinite && cellSize.x > 0 && cellSize.y > 0 && exaggeration.isFinite && exaggeration >= 0, .parameters)
        let slopeScale = exaggeration / cellSize
        try RenderingError.require(slopeScale.x.isFinite && slopeScale.y.isFinite, .parameters)
        let most = Int(shader_most_terrain_lights)
        try RenderingError.require(lights.count <= most, .capacity(lights.count, limit: most))
        let sources = lights.filter { light in light.weight > 0 }.map { light in
            TerrainLightRecord(toward: PackedFloat3(x: light.toward.x, y: light.toward.y, z: light.toward.z), weight: light.weight)
        }
        let record = HillshadeRecord(rise: slopeScale, strength: unit(strength), ambient: unit(ambient), aspect: unit(aspectWeight), lights: UInt32(sources.count), colors: ramp.count)
        return EffectLibrary.pass(
            "hillshade", textures: [target, terrain],
            buffers: [.value(record), .array(ramp.stops, accesses: []), .array(sources.isEmpty ? [TerrainLightRecord()] : sources, accesses: [])])
    }

    public static func lineConvolution(
        _ vectors: any MTLTexture, into target: any MTLTexture, direction: Direction, ramp: VisualizationRamp, magnitude: ClosedRange<Float>, length: Float, noiseScale: Float, steps: UInt8 = 16,
        phase: Float = 0, contrast: Float = 1, tintVariation: Float = 0.5, ripple: Float = 0.3, seed: UInt32 = 0
    ) throws(RenderingError) -> [Pass] {
        try target.validateWrite(inputs: [vectors], matchingSize: false)
        let scale = try Self.scale(magnitude)
        let most = Int(shader_most_convolution_steps)
        try RenderingError.require(Int(steps) <= most, .capacity(Int(steps), limit: most))
        let count = max(1, Int(steps))
        let turn = phase.isFinite ? phase.truncatingRemainder(dividingBy: 1) : 0
        let share = unit(ripple)
        let axes: UInt32 = direction == .axes ? 1 : 0
        let weights = (1...count).map { step -> SIMD2<Float> in
            let place = Float(step) / Float(count + 1)
            let waves = SIMD2(cos(2 * .pi * (-place - turn)), cos(2 * .pi * (place - turn)))
            return (0.5 + 0.5 * cos(.pi * place)) * (1 - share + share * waves)
        }
        let tile = Int(shader_convolution_tile)
        let noise = try scratch(on: target.device, .r8Unorm, width: tile, height: tile, label: "ConvolutionNoise")
        let field = try scratch(on: target.device, .rgba16Float, width: vectors.width, height: vectors.height, label: "ConvolutionField")
        let record = LineConvolutionRecord(
            grain: extent(target) / (max(0.5, noiseScale) * Float(tile)), length: max(0, length), drift: turn / Float(tile), contrast: max(0, contrast), tint: unit(tintVariation), steps: UInt32(count),
            axes: axes, colors: ramp.count)
        return [
            EffectLibrary.pass("convolution_noise", textures: [noise], buffers: [.value(seed)]),
            EffectLibrary.pass("convolution_field", textures: [field, vectors], buffers: [.value(ConvolutionFieldRecord(lowest: scale.x, span: scale.y, axes: axes))]),
            EffectLibrary.pass(
                "line_convolution", textures: [target, field, noise], buffers: [.value(record), .array(ramp.stops, accesses: []), .array(weights, accesses: [])])
        ]
    }
}

extension RasterVisualization {
    static func grid(_ width: Int, _ height: Int = 1, _ depth: Int = 1) -> MTLSize { MTLSize(width: width, height: height, depth: depth) }

    static func extent(_ texture: any MTLTexture) -> SIMD2<Float> { SIMD2(Float(texture.width), Float(texture.height)) }

    static func unit(_ value: Float) -> Float { value.isFinite ? min(max(value, 0), 1) : 0 }

    static func scratch(on device: any MTLDevice, _ format: MTLPixelFormat, width: Int, height: Int, label: String) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .shaderWrite]
        return try device.texture(descriptor, label: label)
    }

    static func scale(_ domain: ClosedRange<Float>) throws(RenderingError) -> SIMD2<Float> {
        let width = domain.upperBound - domain.lowerBound
        try RenderingError.require(width.isFinite && width > 0, .parameters)
        return SIMD2(domain.lowerBound, width)
    }

    static func spans<Element>(_ rows: [[Element]], limit: Int = Int(UInt32.max)) throws(RenderingError) -> [SIMD2<UInt32>] {
        let offsets = rows.reductions(0) { offset, row in offset + row.count }
        let count = offsets.last ?? 0
        try RenderingError.require(count <= limit, .capacity(count, limit: limit))
        return offsets.adjacentPairs().map { start, end in SIMD2(UInt32(start), UInt32(end)) }
    }
}
