internal import Algorithms
public import Color
internal import Darwin
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal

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
        public var level: Int? = nil
        public var minimumTransmission: Float = 0.1
        public var airTolerance: Float = 0.25
        public var veilPower: Float = 4
        public var spread: Float = 0.07
        public var selectivity: Float = 1
        public var smoothness: Float = 0.1
        public var clipping: Float = .infinity

        fileprivate func shared(among halvings: Int) -> Int {
            switch veil {
            case .measured: level ?? max(1, halvings - 6)
            case .given, .depth: level ?? 0
            }
        }

        fileprivate func record(sharing level: Int) -> ImagingLayout.Haze {
            .init(
                air: .init(air ?? .one), measured_air: air == nil ? 1 : 0, strength: strength, minimum_transmission: minimumTransmission, air_tolerance: airTolerance, veil_level: UInt32(level),
                veil_power: veilPower, spread: spread, selectivity: selectivity, smoothness: smoothness, clipping: clipping)
        }

        fileprivate func share(like target: any MTLTexture) throws(RenderingError) -> (texture: (any MTLTexture)?, pass: Pass?) {
            switch veil {
            case .measured: return (nil, nil)
            case .given(let share):
                try ImageGPU.match([share], target)
                return (share, nil)
            case .depth(let distances, let density):
                try ImageGPU.match([distances], target)
                try RenderingError.require(density.isFinite && density >= 0, .parameters)
                let share = try ImageGPU.surface(target, format: .r16Float)
                return (share, ImageGPU.kernel("imaging_depth_veil", into: share, reading: [distances], buffers: [.value(Depth_veil(density: density))]))
            }
        }
    }

    public var gains: [Float] = []
    public var contrast: SIMD2<Float> = SIMD2(1, 1)
    public var lift: SIMD2<Float> = SIMD2(0, 0)
    public var equalization: Tone_equalization? = nil
    public var detail: SIMD2<Float> = SIMD2(1, 1)
    public var reach: Float = 2
    public var edge: Float = 1
    public var noise: Float = 0.02
    public var range: ClosedRange<Float> = -9...6
    public var pivot: Float = 0.18
    public var base: Int? = nil
    public var haze: Haze? = nil
    public var luminance: SIMD3<Float> = Gamut.sRGB.luminanceWeights

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target)
        let (short, long) = (min(source.width, source.height), max(source.width, source.height))
        let intervals = ((range.upperBound - range.lowerBound) / edge).rounded(.up)
        let most = Int(local_tone_levels)
        try RenderingError.require(
            short >= 8 && edge > 0 && intervals < Float(local_tone_references) && reach > 0 && noise >= 0 && pivot > 0 && gains.allSatisfy(\.isFinite) && (base.map { (0...most).contains($0) } ?? true)
                && [edge, reach, noise, pivot].allSatisfy(\.isFinite) && [contrast, lift, detail].allSatisfy { $0.x.isFinite && $0.y.isFinite }, .parameters)
        try RenderingError.require(equalization?.fits(target) ?? true, .parameters)
        try RenderingError.require(
            haze.map { haze in
                haze.strength.isFinite && haze.minimumTransmission > 0 && haze.minimumTransmission <= 1 && haze.veilPower.isFinite && haze.veilPower > 0
                    && (haze.level.map { (0...most).contains($0) } ?? true)
            } ?? true, .parameters)
        let clearing = haze?.strength == 0 ? nil : haze
        let halvings = Int.bitWidth - 1 - short.leadingZeroBitCount
        let last = min(most, Int.bitWidth - (long - 1).leadingZeroBitCount)
        let shapes = contrast != .one || lift != .zero || equalization.map { $0.amount != 0 } ?? false
        let shared = min(last, shapes ? base ?? min(halvings - 1, 2 + halvings / 2) : 0)
        let read = min(last, max(shared, gains.lastIndex { $0 != 0 }.map { $0 + 1 } ?? 0))
        let veiled = clearing.map { min(last, $0.shared(among: halvings)) } ?? 0
        let references = max(2, Int(intervals) + 1)
        let record = Local_tone(
            light: .init(luminance), pivot: log2(pivot), contrast: contrast, lift: lift, reach: reach, detail: detail, edge: edge, noise: noise, first_reference: range.lowerBound,
            reference_spacing: edge, references: UInt32(references), levels: UInt32(read), base: UInt32(shared), equalization: equalization ?? .init(),
            haze: clearing?.record(sharing: veiled) ?? .init())
        let settings = Pass.Argument.value(record)
        let share = try clearing?.share(like: target)
        let side = Int(airlight_side)
        let sky = record.haze.measured_air == 0 ? nil : try ImageGPU.surface(target, width: side, height: side, format: .rgba16Float)
        let cells = Pass.Grid.threadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: side, height: side, depth: 1))
        let areas = shapes ? equalization.map { Int($0.columns * $0.rows) } : nil
        let curves = try areas.map { count throws(RenderingError) in try ImageGPU.surface(source, width: Int(tone_curve_bins), height: count, format: .r32Float) }
        let slices = references / 4 + 1
        let levels = try (0..<max(read, veiled)).map { index throws(RenderingError) in
            let level = index + 1
            return try target.layers(
                slices + (level <= veiled ? (references + 1) / 2 : 0), width: 1 + ((source.width - 1) >> level), height: 1 + ((source.height - 1) >> level), format: .rgba16Float)
        }
        let measured = [
            share?.pass, sky.map { ImageGPU.kernel("imaging_airlight", into: $0, reading: [source], buffers: [settings], grid: cells) },
            curves.map {
                ImageGPU.kernel("imaging_tone_curves", into: $0, reading: [source], buffers: [settings], grid: .cooperative(MTLSize(width: 1, height: $0.height, depth: 1), simdgroups: 8))
            },
            levels.first.map {
                ImageGPU.kernel(
                    "imaging_tone_levels", into: $0, reading: [source, sky, share?.texture], buffers: [settings], grid: .threads((width: $0.width, height: $0.height)))
            }
        ]
        let reduced = levels.adjacentPairs().map { finer, coarser in ImageGPU.kernel("imaging_tone_reduced", into: coarser, reading: [finer]) }
        let weights = gains.prefix(read) + repeatElement(0, count: max(1, read) - min(gains.count, read))
        let bindings = Pass.bindings([target, source, curves, sky, share?.texture], buffers: [settings, nil, .buffer(try target.device.buffer(copying: Array(weights).span))])
            .merging([.texture(5): .textures(levels + repeatElement(nil, count: most - levels.count))]) { _, bound in bound }
        return measured.compactMap(\.self) + reduced + [Pass("imaging_local_tone", bindings: bindings, library: .rendering)]
    }
}

@MemberwiseInit(.public) public struct ImageGuidedFilter: Sendable {
    public var radius: Int
    public var tolerance: Float
    public var downsample: Int? = nil
    public var color: Float = 1
    public var black: Float = 0
    public var averagesRedAlone: Bool = false
    public var luminance: SIMD3<Float> = Gamut.sRGB.luminanceWeights

    public func passes(from source: any MTLTexture, guide: (any MTLTexture)? = nil, into target: any MTLTexture, luminance: SIMD3<Float> = Gamut.sRGB.luminanceWeights) throws(RenderingError) -> [Pass]
    {
        let variance = tolerance * tolerance
        let reduction = downsample ?? Int(imaging_guided_reduction(UInt32(clamping: radius)))
        try RenderingError.require(
            radius > 0 && variance > 0 && variance.isFinite && reduction > 0 && color.isFinite && color >= 0 && black.isFinite && black >= 0
                && [luminance.x, luminance.y, luminance.z].allSatisfy(\.isFinite), .parameters)
        let record = Imaging_guided(guide: .init(light: .init(luminance), color: color, black: black), tolerance: variance, radius: UInt32(clamping: 1 + (radius - 1) / reduction))
        let grid = (width: 1 + (target.width - 1) / reduction, height: 1 + (target.height - 1) / reduction)
        let isColored = color > 0
        func planes(_ layers: Int) throws(RenderingError) -> any MTLTexture { try source.layers(layers, width: grid.width, height: grid.height, format: .rgba32Float) }
        let layers = averagesRedAlone ? (moments: isColored ? 4 : 2, lines: 1) : isColored ? (moments: 7, lines: 4) : (moments: 3, lines: 2)
        let (moments, across, fit, smoothed) = (try planes(layers.moments), try planes(layers.moments), try planes(layers.lines), try planes(layers.lines))
        func kernel(_ name: String, into output: any MTLTexture, reading inputs: [(any MTLTexture)?], down: Bool = false, fitted: Bool = false, grid: Pass.Grid? = nil) -> Pass {
            Pass(
                name, bindings: Pass.bindings([output] + inputs, buffers: [.value(record)]), library: .rendering,
                constants: [
                    Int(imaging_guided_constant_scalar.rawValue): .bool(averagesRedAlone), Int(imaging_guided_constant_colored.rawValue): .bool(isColored),
                    Int(imaging_guided_constant_column.rawValue): .bool(down), Int(imaging_guided_constant_fitted.rawValue): .bool(fitted)
                ], grid: grid)
        }
        func averaged(_ input: any MTLTexture, _ output: any MTLTexture, down: Bool, fitted: Bool = false) -> Pass {
            kernel("imaging_guided_average", into: output, reading: [input], down: down, fitted: fitted, grid: .threads(grid))
        }
        return [
            kernel("imaging_guided_moments", into: moments, reading: [source, guide ?? source, weights], grid: .threads(grid)), averaged(moments, across, down: false),
            averaged(across, fit, down: true, fitted: true), averaged(fit, smoothed, down: false), averaged(smoothed, fit, down: true),
            kernel("imaging_guided", into: target, reading: [guide ?? source, fit])
        ]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Tone_equalization {
    private static let mostAreas: UInt32 = 64

    fileprivate func fits(_ target: any MTLTexture) -> Bool {
        (1...Self.mostAreas).contains(columns) && (1...Self.mostAreas).contains(rows) && Int(columns) <= target.width && Int(rows) <= target.height && darkest.isFinite && range.isFinite && range > 0
            && limit.isFinite && limit >= 1 && amount.isFinite
    }
}

extension Pass.Grid { fileprivate static func threads(_ size: (width: Int, height: Int)) -> Self { .threads(MTLSize(width: size.width, height: size.height, depth: 1)) } }

extension MTLTexture {
    fileprivate func layers(_ count: Int, width: Int, height: Int, format: MTLPixelFormat) throws(RenderingError) -> any MTLTexture {
        let layout = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        (layout.textureType, layout.arrayLength, layout.storageMode, layout.usage) = (.type2DArray, count, .private, [.shaderRead, .shaderWrite])
        return try device.texture(layout)
    }
}
