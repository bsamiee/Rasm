internal import Algorithms
internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import simd

// --- [MODELS] --------------------------------------------------------------------------

public struct VisualizationRamp: Sendable {
    public let stops: [SIMD4<Float>]

    public init(_ stops: [SIMD4<Float>]) {
        precondition(!stops.isEmpty && stops.count <= Int(UInt32.max) && stops.allSatisfy { color in color.indices.allSatisfy { color[$0].isFinite } && 0...1 ~= color.w })
        self.stops = stops
    }

    internal var count: UInt32 { UInt32(stops.count) }
}

public enum RasterVisualization: Sendable {
    public enum Axis: UInt32, Sendable {
        case horizontal
        case vertical
    }

    public enum Comparison: Equatable, Sendable {
        case split(location: Float, along: Axis)
        case blink(showSecond: Bool)
        case perceptual(tolerance: Float, gain: Float, alignmentRadius: UInt8)
        case signedLightness(tolerance: Float, gain: Float, alignmentRadius: UInt8)

        internal var traits: (mode: ComparisonMode, axis: UInt32, radius: UInt32, style: SIMD4<Float>) {
            switch self {
            case .split(let divider, let axis): (.split, axis.rawValue, 0, SIMD4(RasterVisualization.unit(divider), 0, 0, 0))
            case .blink(let second): (.blink, 0, 0, SIMD4(0, second ? 1 : 0, 0, 0))
            case .perceptual(let tolerance, let gain, let radius): (.perceptual, 0, UInt32(radius), SIMD4(0, 0, max(0, tolerance), max(0, gain)))
            case .signedLightness(let tolerance, let gain, let radius): (.signedLightness, 0, UInt32(radius), SIMD4(0, 0, max(0, tolerance), max(0, gain)))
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

    // --- [IMAGES]

    public static func compare(
        _ reference: any MTLTexture, with candidate: any MTLTexture, into target: any MTLTexture, mode: Comparison, ramp: VisualizationRamp, alignment: simd_float3x3 = matrix_identity_float3x3
    ) throws(RenderingError) -> Pass {
        try target.validateWrite(inputs: [reference, candidate], matchingSize: false)
        let traits = mode.traits
        let linear = SIMD4(alignment[0].x, alignment[1].x, alignment[0].y, alignment[1].y)
        let shift = SIMD4(alignment[2], 0)
        let setup = ImageComparisonRecord(transform: linear, style: traits.style, shift: shift)
        return EffectLibrary.pass(
            "image_compare", textures: [target, reference, candidate],
            buffers: [.value(setup), .array(ramp.stops, accesses: []), .value(SIMD4(traits.mode.rawValue, ramp.count, traits.radius, traits.axis))])
    }

    // --- [SCALAR_FIELDS]

    public static func heatCells(
        _ values: any MTLTexture, into target: any MTLTexture, domain: ClosedRange<Float>, ramp: VisualizationRamp, gap: Float = 0, cornerRadius: Float = 0, smoothing: Float = 0, levels: UInt16 = 0,
        missing: SIMD4<Float> = .zero, hatch: SIMD4<Float> = .zero, hatchPitch: Float = 8, hatchAngle: Float = .pi / 4, hatchWidth: Float = 2, hatchPhase: Float = 0
    ) throws(RenderingError) -> Pass {
        try target.validateWrite(inputs: [values], matchingSize: false)
        let scale = try Self.scale(domain)
        let diagonal = Float.pi / 4
        let config = HeatCellsRecord(
            missing: missing, hatch: hatch, domain: scale, gap: max(0, gap), corner_radius: max(0, cornerRadius), smoothing: unit(smoothing), levels: UInt32(levels), hatch_pitch: max(1, hatchPitch),
            hatch_angle: hatchAngle.isFinite ? hatchAngle.truncatingRemainder(dividingBy: 2 * .pi) - diagonal : 0, hatch_width: hatchWidth.isFinite ? max(0, hatchWidth) : 0,
            hatch_phase: hatchPhase.isFinite ? hatchPhase.truncatingRemainder(dividingBy: 1) : 0)
        return EffectLibrary.pass("heat_cells", textures: [target, values], buffers: [.value(config), .array(ramp.stops, accesses: []), .value(ramp.count)])
    }

    public static func hillshade(
        _ terrain: any MTLTexture, into target: any MTLTexture, cellSize: SIMD2<Float>, exaggeration: Float, lights: [TerrainLight], ramp: VisualizationRamp, ambient: Float = 0.25, strength: Float = 1
    ) throws(RenderingError) -> Pass {
        try target.validateWrite(inputs: [terrain], matchingSize: false)
        try RenderingError.require(cellSize.x.isFinite && cellSize.y.isFinite && cellSize.x > 0 && cellSize.y > 0 && exaggeration.isFinite && exaggeration >= 0, .parameters)
        let slopeScale = exaggeration / cellSize
        try RenderingError.require(slopeScale.x.isFinite && slopeScale.y.isFinite, .parameters)
        let peak = lights.lazy.map(\.weight).max() ?? 0
        let sources = peak > 0 ? lights.map { light in SIMD4(light.toward, light.weight / peak) } : [.zero]
        return EffectLibrary.pass(
            "hillshade", textures: [target, terrain],
            buffers: [
                .value(SIMD4(slopeScale.x, slopeScale.y, RasterVisualization.unit(strength), RasterVisualization.unit(ambient))), .array(ramp.stops, accesses: []), .array(sources, accesses: []),
                .value(SIMD2(ramp.count, peak > 0 ? UInt32(clamping: lights.count) : 0))
            ])
    }

    // --- [VECTOR_FIELDS]

    public static func lineConvolution(
        _ vectors: any MTLTexture, into target: any MTLTexture, direction: Direction, ramp: VisualizationRamp, magnitude: ClosedRange<Float>, length: Float, noiseScale: Float, steps: UInt8 = 16,
        phase: Float = 0, contrast: Float = 1, tintVariation: Float = 0.5, seed: UInt32 = 0
    ) throws(RenderingError) -> Pass {
        try target.validateWrite(inputs: [vectors], matchingSize: false)
        let scale = try RasterVisualization.scale(magnitude)
        let settings = LineConvolutionRecord(
            config: SIMD4(max(0.5, noiseScale), max(0, length), phase.isFinite ? phase.truncatingRemainder(dividingBy: 1) : 0, max(0, contrast)),
            range: SIMD4(scale.x, scale.y, RasterVisualization.unit(tintVariation), 0))
        return EffectLibrary.pass(
            "line_convolution", textures: [target, vectors],
            buffers: [.value(settings), .array(ramp.stops, accesses: []), .value(SIMD4(ramp.count, max(1, UInt32(steps)), direction == .axes ? 1 : 0, seed))])
    }
}

public struct SpectrogramRing: Sendable {
    public enum Input: UInt32, Sendable {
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
            "spectrogram_append", textures: [texture], buffers: [.buffer(levels, offset: offset), .value(SIMD2(UInt32(head), encoding.rawValue))], grid: .threads(RasterVisualization.grid(bins)))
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
            buffers: [.value(SIMD4(scale.x, scale.y, low, high)), .array(ramp.stops, accesses: []), .value(SIMD4(UInt32(head), UInt32(populatedColumns), ramp.count, logarithmic))])
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RasterVisualization {
    static func grid(_ width: Int, _ height: Int = 1, _ depth: Int = 1) -> MTLSize { MTLSize(width: width, height: height, depth: depth) }

    static func extent(_ texture: any MTLTexture) -> SIMD2<Float> { SIMD2(Float(texture.width), Float(texture.height)) }

    static func unit(_ value: Float) -> Float { value.isFinite ? min(max(value, 0), 1) : 0 }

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
