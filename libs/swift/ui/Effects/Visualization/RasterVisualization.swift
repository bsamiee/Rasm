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
            case .split(let divider, let axis): (.split, axis.rawValue, 0, SIMD4(VisualizationStorage.unit(divider), 0, 0, 0))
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
            precondition(toward.indices.allSatisfy { toward[$0].isFinite } && simd_length_squared(toward) > 0 && weight.isFinite && weight >= 0)
            self.toward = simd_precise_normalize(toward)
            self.weight = weight
        }

        internal var packed: SIMD4<Float> { SIMD4(toward, weight) }
    }

    public enum Direction: Sendable {
        case vectors
        case axes
    }

    // --- [IMAGES]

    public static func compare(
        _ reference: any MTLTexture, with candidate: any MTLTexture, into target: any MTLTexture, mode: Comparison, ramp: VisualizationRamp, alignment: simd_float3x3 = matrix_identity_float3x3
    ) throws(RenderingError) -> Pass {
        try VisualizationStorage.check(target, reading: [reference, candidate])
        let traits = mode.traits
        let linear = SIMD4(alignment[0].x, alignment[1].x, alignment[0].y, alignment[1].y)
        let shift = SIMD4(alignment[2], 0)
        let setup = ImageComparisonRecord(transform: linear, style: traits.style, shift: shift)
        let stops = try VisualizationStorage.shared(ramp.stops, on: target.device, label: "ComparisonRamp")
        return Pass(
            "image_compare",
            [
                "output": .texture(target), "first": .texture(reference), "second": .texture(candidate), "configuration": .value(setup), "ramp": .buffer(stops),
                "options": .value(SIMD4(traits.mode.rawValue, ramp.count, traits.radius, traits.axis))
            ], library: .bundle(EffectLibrary.bundle), grid: .threads(VisualizationStorage.grid(target)))
    }

    // --- [SCALAR_FIELDS]

    public static func heatCells(
        _ values: any MTLTexture, into target: any MTLTexture, domain: ClosedRange<Float>, ramp: VisualizationRamp, gap: Float = 0, cornerRadius: Float = 0, smoothing: Float = 0, levels: UInt16 = 0,
        missing: SIMD4<Float> = .zero, hatch: SIMD4<Float> = .zero, hatchPitch: Float = 8
    ) throws(RenderingError) -> Pass {
        try VisualizationStorage.check(target, reading: [values])
        let scale = try VisualizationStorage.scale(domain)
        let config = HeatCellsRecord(
            geometry: SIMD4(scale.x, scale.y, max(0, gap), max(0, cornerRadius)), treatment: SIMD4(VisualizationStorage.unit(smoothing), max(1, hatchPitch), Float(levels), 0), missing: missing,
            hatch: hatch)
        return Pass(
            "heat_cells",
            [
                "output": .texture(target), "field": .texture(values), "configuration": .value(config),
                "ramp": .buffer(try VisualizationStorage.shared(ramp.stops, on: target.device, label: "HeatRamp")), "count": .value(ramp.count)
            ], library: .bundle(EffectLibrary.bundle), grid: .threads(VisualizationStorage.grid(target)))
    }

    public static func hillshade(
        _ terrain: any MTLTexture, into target: any MTLTexture, cellSize: SIMD2<Float>, exaggeration: Float, lights: [TerrainLight], ramp: VisualizationRamp, ambient: Float = 0.25
    ) throws(RenderingError) -> Pass {
        try VisualizationStorage.check(target, reading: [terrain])
        try RenderingError.require(cellSize.x.isFinite && cellSize.y.isFinite && cellSize.x > 0 && cellSize.y > 0 && exaggeration.isFinite && exaggeration >= 0, .parameters)
        let sources = try VisualizationStorage.shared(lights.map(\.packed), on: target.device, label: "TerrainLights")
        return Pass(
            "hillshade",
            [
                "output": .texture(target), "heights": .texture(terrain), "options": .value(SIMD4(cellSize.x, cellSize.y, exaggeration, VisualizationStorage.unit(ambient))),
                "ramp": .buffer(try VisualizationStorage.shared(ramp.stops, on: target.device, label: "SlopeRamp")), "lights": .buffer(sources),
                "counts": .value(SIMD2(ramp.count, UInt32(lights.count)))
            ], library: .bundle(EffectLibrary.bundle), grid: .threads(VisualizationStorage.grid(target)))
    }

    // --- [VECTOR_FIELDS]

    public static func lineConvolution(
        _ vectors: any MTLTexture, into target: any MTLTexture, direction: Direction, ramp: VisualizationRamp, magnitude: ClosedRange<Float>, length: Float, noiseScale: Float, steps: UInt8 = 16,
        phase: Float = 0, contrast: Float = 1, tintVariation: Float = 0.5, seed: UInt32 = 0
    ) throws(RenderingError) -> Pass {
        try VisualizationStorage.check(target, reading: [vectors])
        let scale = try VisualizationStorage.scale(magnitude)
        let settings = LineConvolutionRecord(
            config: SIMD4(max(0.5, noiseScale), max(0, length), phase.isFinite ? phase.truncatingRemainder(dividingBy: 1) : 0, max(0, contrast)),
            range: SIMD4(scale.x, scale.y, VisualizationStorage.unit(tintVariation), 0))
        return Pass(
            "line_convolution",
            [
                "output": .texture(target), "vectors": .texture(vectors), "options": .value(settings),
                "ramp": .buffer(try VisualizationStorage.shared(ramp.stops, on: target.device, label: "VelocityRamp")),
                "counts": .value(SIMD4(ramp.count, max(1, UInt32(steps)), direction == .axes ? 1 : 0, seed))
            ], library: .bundle(EffectLibrary.bundle), grid: .threads(VisualizationStorage.grid(target)))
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
        texture = try VisualizationStorage.texture(ring, on: device, label: "Spectrogram")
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
        let pass = Pass(
            "spectrogram_append", ["levels": .buffer(levels, offset: offset), "column": .value(SIMD2(UInt32(head), encoding.rawValue)), "ring": .texture(texture)],
            library: .bundle(EffectLibrary.bundle), grid: .threads(VisualizationStorage.grid(bins)))
        return (Self(texture: texture, head: (head + 1) % texture.width, populatedColumns: min(populatedColumns + 1, texture.width)), pass)
    }

    public func resolve(into target: any MTLTexture, decibels domain: ClosedRange<Float>, frequencies: FrequencyAxis, ramp: VisualizationRamp) throws(RenderingError) -> Pass {
        try VisualizationStorage.check(target, reading: [texture])
        let scale = try VisualizationStorage.scale(domain)
        let (low, high, logarithmic): (Float, Float, UInt32) =
            switch frequencies {
            case .linear(let bins): (max(0, bins.lowerBound), max(0, bins.upperBound), 0)
            case .logarithmic(let bins): (log2(max(1, bins.lowerBound)), log2(max(1, bins.upperBound)), 1)
            }
        try RenderingError.require(low.isFinite && high.isFinite, .parameters)
        return Pass(
            "spectrogram_resolve",
            [
                "output": .texture(target), "ring": .texture(texture), "mapping": .value(SIMD4(scale.x, scale.y, low, high)),
                "ramp": .buffer(try VisualizationStorage.shared(ramp.stops, on: target.device, label: "SpectrogramRamp")),
                "history": .value(SIMD4(UInt32(head), UInt32(populatedColumns), ramp.count, logarithmic))
            ], library: .bundle(EffectLibrary.bundle), grid: .threads(VisualizationStorage.grid(target)))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal enum VisualizationStorage {
    static func grid(_ width: Int, _ height: Int = 1, _ depth: Int = 1) -> MTLSize { MTLSize(width: width, height: height, depth: depth) }

    static func grid(_ texture: any MTLTexture) -> MTLSize { grid(texture.width, texture.height) }

    static func extent(_ texture: any MTLTexture) -> SIMD2<Float> { SIMD2(Float(texture.width), Float(texture.height)) }

    static func unit(_ value: Float) -> Float { value.isFinite ? min(max(value, 0), 1) : 0 }

    static func scale(_ domain: ClosedRange<Float>) throws(RenderingError) -> SIMD2<Float> {
        let width = domain.upperBound - domain.lowerBound
        try RenderingError.require(width.isFinite && width > 0, .parameters)
        return SIMD2(domain.lowerBound, width)
    }

    static func check(_ target: any MTLTexture, reading inputs: [any MTLTexture], usage: MTLTextureUsage = .shaderWrite) throws(RenderingError) {
        try RenderingError.require(target.textureType == .type2D, .textureType(target.textureType))
        try RenderingError.require(target.usage.contains(usage), .textureUsage(target.usage))
        try RenderingError.require(inputs.allSatisfy { input in input.device === target.device }, .sameDevice)
        switch inputs.first(where: { $0.textureType != .type2D }) {
        case let invalid?: throw .init(.unmet(.textureType(invalid.textureType)))
        case nil: ()
        }
        switch inputs.first(where: { !$0.usage.contains(.shaderRead) }) {
        case let invalid?: throw .init(.unmet(.textureUsage(invalid.usage)))
        case nil: ()
        }
        try RenderingError.require(!inputs.contains { input in StorageIdentity.overlaps(input, target) }, .disjointStorage)
    }

    static func texture(_ descriptor: MTLTextureDescriptor, on device: any MTLDevice, label: String) throws(RenderingError) -> any MTLTexture {
        let texture: any MTLTexture =
            switch device.makeTexture(descriptor: descriptor) {
            case let texture?: texture
            case nil: throw .init(.unavailable(.texture(width: descriptor.width, height: descriptor.height)))
            }
        texture.label = label
        return texture
    }

    static func buffer(on device: any MTLDevice, length: Int, label: String, options: MTLResourceOptions = .storageModePrivate) throws(RenderingError) -> any MTLBuffer {
        let buffer: any MTLBuffer =
            switch length <= device.maxBufferLength ? device.makeBuffer(length: length, options: options) : nil {
            case let buffer?: buffer
            case nil: throw .init(.unavailable(.buffer(bytes: length)))
            }
        buffer.label = label
        return buffer
    }

    static func shared<Value: BitwiseCopyable>(_ values: [Value], on device: any MTLDevice, label: String) throws(RenderingError) -> any MTLBuffer {
        let stride = MemoryLayout<Value>.stride
        try RenderingError.require(values.count <= device.maxBufferLength / stride, .capacity(values.count, limit: device.maxBufferLength / stride))
        let output = try buffer(on: device, length: max(1, values.count) * stride, label: label, options: .storageModeShared)
        values.span.withUnsafeBytes { source in
            switch source.baseAddress {
            case let base?: unsafe output.contents().copyMemory(from: base, byteCount: source.count)
            case nil: ()
            }
        }
        return output
    }
}
