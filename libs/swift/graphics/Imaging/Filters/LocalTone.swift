internal import Algorithms
public import Color
internal import Darwin
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ImageLocalTone: Sendable {
    @MemberwiseInit(.public) public struct Haze: Sendable {
        public enum Veil: Sendable {
            case measured
            case given(any MTLTexture)
            case depth(any MTLTexture, density: Float)
        }

        public var strength: Float
        public var air: SIMD3<Float>? = nil
        public var veil: Veil = .measured
        public var minimumTransmission: Float = 0.1
        public var airTolerance: Float = 0.25
        public var veilPower: Float = 4
        public var measurement: Airlight = Airlight(spread: 0.07, selectivity: 1, smoothness: 0.1, clipping: .infinity)

        fileprivate var isMeasured: Bool {
            switch veil {
            case .measured: true
            case .given, .depth: false
            }
        }

        fileprivate func shares(like target: any MTLTexture) throws(RenderingError) -> (texture: (any MTLTexture)?, pass: Pass?) {
            switch veil {
            case .measured: return (nil, nil)
            case .given(let share):
                try ImageGPU.match([share], target)
                return (strength == 0 ? nil : share, nil)
            case .depth(let distances, let density):
                try ImageGPU.match([distances], target)
                try RenderingError.require(density.isFinite && density >= 0, .parameters)
                let share = strength == 0 ? nil : try ImageGPU.surface(target, format: .r16Float)
                let pass = share.map { ImageGPU.kernel("depth_veil", into: $0, reading: [distances], buffers: [.value(Depth_veil(density: density))]) }
                return (share, pass)
            }
        }
    }

    public var gains: [Float] = []
    public var contrast: SIMD2<Float> = SIMD2(1, 1)
    public var lift: SIMD2<Float> = SIMD2(0, 0)
    public var detail: SIMD2<Float> = SIMD2(1, 1)
    public var reach: Float = 2
    public var edge: Float = 1
    public var noise: Float = 0.02
    public var range: ClosedRange<Float> = -9...6
    public var pivot: Float = 0.18
    public var haze: Haze? = nil
    public var luminance: SIMD3<Float> = Gamut.sRGB.luminanceWeights

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target)
        let short = min(source.width, source.height)
        let intervals = ((range.upperBound - range.lowerBound) / edge).rounded(.up)
        try RenderingError.require(
            short >= 8 && edge > 0 && intervals < Float(local_tone_references) && reach > 0 && noise >= 0 && pivot > 0 && gains.allSatisfy(\.isFinite)
                && [edge, reach, noise, pivot].allSatisfy(\.isFinite) && [contrast, lift, detail].allSatisfy { $0.x.isFinite && $0.y.isFinite }
                && (haze.map { $0.strength.isFinite && $0.minimumTransmission > 0 && $0.minimumTransmission <= 1 && $0.veilPower.isFinite && $0.veilPower > 0 } ?? true), .parameters)
        let clearing = haze?.strength == 0 ? nil : haze
        let measured = clearing?.isMeasured ?? false
        let halvings = short.leadingZeroBitCount.distance(to: Int.bitWidth - 1)
        let last = Int.bitWidth - (max(source.width, source.height) - 1).leadingZeroBitCount
        let bands = gains.lastIndex { $0 != 0 }.map { $0 + 1 } ?? 0
        let shaping =
            switch (contrast, lift) {
            case (.one, .zero): 0
            default: min(halvings - 1, 2 + halvings / 2)
            }
        let levels = min(last, max(bands, shaping))
        let veil = measured ? max(1, halvings - 6) : 0
        let references = max(2, Int(intervals) + 1)
        let pairs = (references + 1) / 2
        let air = clearing?.air ?? SIMD3(repeating: 1)
        let atmosphere = try clearing.flatMap { $0.air == nil ? $0.measurement : nil }.map { measurement throws(RenderingError) in
            let side = Int(airlight_side)
            let sky = try ImageGPU.surface(target, width: side, height: side, format: .rgba16Float)
            let pass = ImageGPU.kernel(
                "airlight", into: sky, reading: [source], buffers: [.value(measurement)],
                grid: .threadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: side, height: side, depth: 1)))
            return (texture: sky, pass: pass)
        }
        let base = Local_tone(
            luminance: .init(x: luminance.x, y: luminance.y, z: luminance.z), pivot: log2f(pivot), contrast: .init(x: contrast.x, y: contrast.y), lift: .init(x: lift.x, y: lift.y), reach: reach,
            detail: .init(x: detail.x, y: detail.y), edge: edge, noise: noise, first_reference: range.lowerBound, reference_spacing: edge, references: UInt32(references), gain: 0, coarsest: 0,
            measured_air: atmosphere == nil ? 0 : 1, veil_level: UInt32(veil), veil_power: clearing?.veilPower ?? 1,
            haze: .init(
                air: .init(x: air.x, y: air.y, z: air.z), strength: clearing?.strength ?? 0, minimum_transmission: clearing?.minimumTransmission ?? 1, air_tolerance: clearing?.airTolerance ?? 0))
        func record(at level: Int) -> Pass.Argument {
            var record = base
            (record.gain, record.coarsest) = (gains.indices.contains(level) ? gains[level] : 0, level == levels ? 1 : 0)
            return .value(record)
        }
        let fields = try (1..<(max(levels, veil) + 1)).map { level throws(RenderingError) in
            try target.layers(1 + pairs * (level <= veil ? 2 : 1), width: 1 + ((source.width - 1) >> level), height: 1 + ((source.height - 1) >> level), format: .rgba16Float)
        }
        let changes = try fields.prefix(levels).map { field throws(RenderingError) in try ImageGPU.surface(target, width: field.width, height: field.height, format: .r16Float) }
        let veiled = try haze?.shares(like: target)
        let pyramid = fields.first.map { first in
            ImageGPU.kernel("local_tone_fields", into: first, reading: [source, atmosphere?.texture], buffers: [record(at: 1)], grid: .threads((width: first.width, height: first.height)))
        }
        let reduced = fields.adjacentPairs().map { finer, coarser in ImageGPU.kernel("local_tone_reduce", into: coarser, reading: [finer]) }
        let collapsed = changes.indices.reversed().map { index in
            let level = index + 1
            let coarser = min(level, levels - 1)
            return ImageGPU.kernel("local_tone_collapse", into: changes[index], reading: [fields[index], fields[coarser], level == levels ? source : changes[coarser]], buffers: [record(at: level)])
        }
        let slots: [(any MTLTexture)?] = [target, source, changes.isEmpty ? nil : fields.first, changes.first, measured ? fields[veil - 1] : nil, atmosphere?.texture, veiled?.texture]
        let toned = Pass("local_tone", bindings: Pass.bindings(slots, buffers: [record(at: 0)]), library: .rendering)
        let stages: [[Pass]] = [[veiled?.pass, atmosphere?.pass, pyramid].compactMap(\.self), reduced, collapsed, [toned]]
        return stages.flatMap(\.self)
    }
}

@MemberwiseInit(.public) public struct ImageGuidedFilter: Sendable {
    public let radius: Int
    public let tolerance: Float
    @Init(default: 4) public let downsample: Int
    @Init(default: 4) public let channels: UInt32

    public func passes(from source: any MTLTexture, guide: (any MTLTexture)? = nil, into target: any MTLTexture, luminance: SIMD3<Float> = Gamut.sRGB.luminanceWeights) throws(RenderingError) -> [Pass]
    {
        let variance = tolerance * tolerance
        try RenderingError.require(radius > 0 && variance > 0 && variance.isFinite && downsample > 0 && (channels == 1 || channels == 4), .parameters)
        let grid = (width: 1 + (target.width - 1) / downsample, height: 1 + (target.height - 1) / downsample)
        let reach = UInt32(clamping: 1 + (radius - 1) / downsample)
        let light = Pass.Argument.value(Guide_light(luminance: .init(x: luminance.x, y: luminance.y, z: luminance.z), external: guide == nil ? 0 : 1))
        let pairs = try (channels == 1 ? [1, 1] : [3, 2]).map { layers throws(RenderingError) in
            (try source.layers(layers, width: grid.width, height: grid.height, format: .rgba32Float), try source.layers(layers, width: grid.width, height: grid.height, format: .rgba32Float))
        }
        let (moments, fit) = (pairs[0], pairs[1])
        func averaged(_ input: any MTLTexture, _ output: any MTLTexture, column: UInt32, tolerance: Float = 0) -> Pass {
            ImageGPU.kernel("guided_average", into: output, reading: [input], buffers: [.value(Guided_average(radius: reach, column: column, tolerance: tolerance))], grid: .threads(grid))
        }
        return [
            ImageGPU.kernel("guided_moments", into: moments.0, reading: [source, guide ?? source], buffers: [light], grid: .threads(grid)), averaged(moments.0, moments.1, column: 0),
            averaged(moments.1, fit.0, column: 1, tolerance: variance), averaged(fit.0, fit.1, column: 0), averaged(fit.1, fit.0, column: 1),
            ImageGPU.kernel("guided_reconstruction", into: target, reading: [guide ?? source, fit.0], buffers: [light])
        ]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Pass.Grid { fileprivate static func threads(_ size: (width: Int, height: Int)) -> Self { .threads(MTLSize(width: size.width, height: size.height, depth: 1)) } }

extension MTLTexture {
    fileprivate func layers(_ count: Int, width: Int, height: Int, format: MTLPixelFormat) throws(RenderingError) -> any MTLTexture {
        let layout = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        (layout.textureType, layout.arrayLength, layout.storageMode, layout.usage) = (.type2DArray, count, .private, [.shaderRead, .shaderWrite])
        return try device.texture(layout)
    }
}
