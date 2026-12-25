internal import Color
public import CoreGraphics
internal import CoreText
internal import EffectsLayout
public import ImagingLayout
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
@unsafe @preconcurrency internal import MetalKit
public import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum MediaFunction: String, EffectFunction {
    case grain = "film_grain"
    case damage = "film_damage"
    case phosphor
    case tape = "tape_static"
    case glitch = "block_glitch"
    case jpeg = "jpeg_blocks"
    case bayer = "dither_bayer"
    case gradient = "dither_gradient"
    case white = "dither_white"
    case blue = "dither_blue"
    case halftone = "halftone_screen"
    case mosaic
    case glyphs = "glyph_mosaic"

    var usage: Shader.UsageType {
        switch self {
        case .grain, .bayer, .gradient, .white, .blue, .halftone: .colorEffect
        case .damage, .phosphor, .tape, .glitch, .jpeg, .mosaic, .glyphs: .layerEffect
        }
    }
}

public enum MediaEffect {
    public struct FilmWindow: Equatable, Sendable {
        public let extent: SIMD2<Int>
        public let origin: SIMD2<Int>

        public init(extent: SIMD2<Int>, origin: SIMD2<Int> = .zero) throws(RenderingError) {
            try RenderingError.require((0..<2).allSatisfy { extent[$0] > 0 && origin[$0] >= 0 && origin[$0] < extent[$0] }, .region)
            self.extent = extent
            self.origin = origin
        }

        fileprivate var shortSide: Float { Float(min(extent.x, extent.y)) }
        fileprivate var centerOffset: SIMD2<Float> { SIMD2<Float>(origin) - 0.5 * SIMD2<Float>(extent) }
    }

    public enum DitherMode: CaseIterable, Sendable {
        case bayer4x4
        case interleavedGradientNoise
        case pcgWhiteNoise

        fileprivate var function: MediaFunction {
            switch self {
            case .bayer4x4: .bayer
            case .interleavedGradientNoise: .gradient
            case .pcgWhiteNoise: .white
            }
        }
    }

    // --- [EFFECTS]

    @MemberwiseInit(.public) public struct Grain: DrawnEffect {
        public var amount: CGFloat = 0.08
        public var grainSize: CGFloat = 1
        public var chromatic: CGFloat = 0.35
        public var seed: UInt32 = 0
        public var rate: Double = 24
        public var layers: SIMD3<Float> = SIMD3(0.75, 0.85, 1.15)
        public var weights: SIMD3<Float> = SIMD3(1, 0.8, 0.35)
        public var shadowEdge: Float = 0.09
        public var midtoneSpan: Float = 0.41
        public var highlightSpan: Float = 0.5
        public var window: FilmWindow? = nil

        public var drivers: EffectDriver { rate > 0 ? .clock : [] }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let deviation = Float(max(0, amount))
            let chroma = unit(chromatic)
            let separate = deviation * chroma.squareRoot()
            let radii = layers * (Float(max(0, grainSize)) / 1080)
            let luma = Gamut.sRGB.luminanceWeights
            let record = GrainParameters(
                draws: .init(), mix: SIMD4(separate, separate, separate, deviation * (1 - chroma).squareRoot()), luminance: .init(x: luma.x, y: luma.y, z: luma.z), shadows: weights.x,
                midtones: weights.y, highlights: weights.z, slopes: SIMD2(1 / max(shadowEdge, .ulpOfOne), 1 / max(highlightSpan, .ulpOfOne)), onset: shadowEdge + midtoneSpan,
                sizes: .init(x: radii.x, y: radii.y, z: radii.z), seed: .init(seed: Int32(bitPattern: seed), period: context.period(rate), stream: SeedStream.filmGrain.rawValue),
                window: window.map { .init(start: $0.centerOffset, shortSide: $0.shortSide) } ?? .init())
            return EffectDraw(MediaFunction.grain, record)
        }
    }

    @MemberwiseInit(.public) public struct Damage: DrawnEffect {
        public var gateWeave: CGFloat = 0.0006
        public var flicker: CGFloat = 0.03
        public var scratches: CGFloat = 1
        public var seed: UInt32 = 0
        public var rate: Double = 18
        public var flickerRate: Double = 12
        public var weaveRate: Double = 3
        public var scratchWidth: CGFloat = 1.25 / 1080
        public var scratchWander: CGFloat = 0.002
        public var scratchRun: Double = 2
        public var scratchRate: Double = 1.2
        public var scratchOpacity: CGFloat = 0.22
        public var hairCount: CGFloat = 0
        public var hairWidth: CGFloat = 2 / 1080
        public var hairLength: CGFloat = 150 / 1080
        public var hairCurl: CGFloat = 1
        public var hairRate: Double = 2.4
        public var gate: CGFloat = 0.12
        public var specks: Scatter = .init(spacing: 0.035, size: 0.0012, density: 0.004, brightness: -0.5, growth: 0.8, life: 1 / 24)
        public var dirt: Scatter = .init(spacing: 0.09, size: 0.003, density: 0.012, brightness: -1, growth: 1, life: 0.18, seed: 1)
        public var blotches: Scatter = .init(spacing: 0.4, size: 0.02, density: 0.12, brightness: -2, growth: 1, life: 0.6, seed: 2)
        public var window: FilmWindow? = nil

        public var drivers: EffectDriver { .clock }
        public var withoutFlashes: Self { with { film in film.flicker = 0 } }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let (time, pixel) = (context.time, Float(context.pixelLength))
            let markPeriod = context.period(4)
            let mark = { (white: Float) in
                FilmMarkParameters(likelihood: 1, white: white, seed: SeedParameters(seed: Int32(bitPattern: seed), period: markPeriod, stream: SeedStream.filmMarks.rawValue))
            }
            let exposure = rate > 0 ? floor(time * rate) / rate : 0
            let spots = { (scatter: Scatter, white: Float, softness: Float) -> (ScatterRecord, FilmSpotParameters) in
                var record = scatter.record(at: exposure, stream: .filmMarks)
                record.elements.seed = SeedParameters(seed: Int32(bitPattern: scatter.seed ^ seed), period: scatter.life > 0 ? 0 : markPeriod, stream: SeedStream.filmMarks.rawValue)
                return (record, FilmSpotParameters(elements: .init(), mark: FilmMarkParameters(likelihood: 0, white: white, seed: .init()), softness: softness))
            }
            let (small, speckMarks) = spots(specks, 0.5, 0.3)
            let (dust, dirtMarks) = spots(dirt, 0, 0.3)
            let (large, blotchMarks) = spots(blotches, 0, 0.85)
            let fine = NoiseOctaves(detail: 1, roughness: 0.5, lacunarity: 2)
            let filmPixels = window?.shortSide ?? size.shortSide / pixel
            let marks = FilmDamageMarks(
                specks: speckMarks, dirt: dirtMarks, blotches: blotchMarks, scratches: mark(0.7), scratchCount: Float(max(0, scratches)), scratchWidth: Float(max(0, scratchWidth)) * filmPixels,
                scratchDrift: Float(time * max(0, scratchRate)), hairs: mark(0), hairCount: Float(max(0, hairCount)), hairWidth: Float(max(0, hairWidth)) * filmPixels,
                hairLength: Float(max(0, hairLength)) * filmPixels, hairCurl: Float(hairCurl), hairDrift: Float(time * max(0, hairRate)), strandOctaves: fine,
                wander: Float(max(0, scratchWander)) * filmPixels, scratchRun: Float(time / max(0.001, scratchRun)), opacity: unit(scratchOpacity), gate: Float(max(0, gate)) * filmPixels,
                window: window.map { SIMD4(Float($0.origin.x), Float($0.origin.y), Float($0.extent.x), Float($0.extent.y)) } ?? .zero)
            let motion = Float(max(0, gateWeave)) * filmPixels * pixel
            let turn = time * max(0, weaveRate)
            let offset = motion * SIMD2(Float(sin(turn + Double(seed))), Float(sin(turn * 0.73 - Double(seed))) / 2)
            let flutter = FlickerGain(
                depth: Float(max(0, flicker)), position: Float(time * max(0, flickerRate)), octaves: fine,
                seed: .init(seed: Int32(bitPattern: seed), period: 0, stream: SeedStream.filmFlicker.rawValue))
            let record = FilmDamageRecord(specks: small, dirt: dust, blotches: large, marks: marks, flutter: flutter, weave: offset)
            return EffectDraw(MediaFunction.damage, record, images: [specks, dirt, blotches].flatMap { scatter in scatter.pictures(in: size) }, reach: .square(motion))
        }
    }

    @MemberwiseInit(.public) public struct CRTRaster: DrawnEffect {
        public var curvature: CGFloat = 0
        public var scanlineStrength: CGFloat = 0.55
        public var maskStrength: CGFloat = 0.22
        public var scanlineCount: CGFloat = 480
        public var triads: Int? = nil
        public var fade: CGFloat = 0
        public var sweepRate: Double = 60_000 / 1001
        public var misalignment: SIMD3<Float> = .zero
        public var interlaced: Bool = false
        public var phosphorGap: CGFloat = 0.16

        public var drivers: EffectDriver { sweepRate > 0 && (fade > 0 || (interlaced && scanlineStrength > 0)) ? .clock : [] }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let pixel = Float(context.pixelLength)
            let (width, height) = (Float(size.width) / pixel, Float(size.height) / pixel)
            let pitch = max(4, triads.map { width / Float(max(1, $0)) } ?? size.shortSide / pixel * 8 / 1080)
            let sweep = context.time * max(0, sweepRate)
            let maxLines = min(CGFloat(Int32.max), CGFloat(max(1, height / 2)))
            let raster = VideoRasterParameters(
                lines: Int32(min(max(1, scanlineCount), maxLines)), interlaced: interlaced ? 1 : 0, count: Int64(context.period(sweepRate)), beam: SIMD2(1, 1),
                mask: PhosphorMaskParameters(gap: min(unit(phosphorGap), Float(1).nextDown), period: SIMD2(1, 2)), pitch: pitch, strength: unit(maskStrength), depth: unit(scanlineStrength),
                misalignment: .init(x: misalignment.x, y: misalignment.y, z: misalignment.z), fade: Float(max(0, fade)), sweep: sweep.isFinite ? Float(sweep - floor(sweep)) : 0)
            let record = PhosphorRecord(raster: raster, curvature: Float(min(max(curvature, 0), 0.5)))
            return EffectDraw(MediaFunction.phosphor, record, reach: CGSize(width: size.width * CGFloat(record.curvature), height: size.height * CGFloat(record.curvature)))
        }
    }

    @MemberwiseInit(.public) public struct VHSStatic: DrawnEffect {
        public var tracking: CGFloat = 0
        public var chromaBleed: CGFloat = 4.5
        public var snowAmount: CGFloat = 0.25
        public var seed: UInt32 = 0
        public var rate: Double = 60_000 / 1001
        public var snowDensity: Varying = 0.003
        public var snowLength: CGFloat = 72 / 1080
        public var noise: CGFloat = 0.03
        public var noiseLink: CGFloat = 0.6
        public var headSwitch: CGFloat = 0.025
        public var lines: Int = 480

        public var drivers: EffectDriver { .clock }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let (shortSide, pixel) = (size.shortSide, Float(context.pixelLength))
            let pixels = shortSide / pixel
            let count = Int32(min(max(1, lines), 16_384))
            let tick = context.period(rate)
            let density = snowDensity.record(at: context.time)
            let snowy = VideoSnowParameters(
                density: .init(coverage: .init(), value: density.value, least: density.least), lines: count, length: max(1, Float(max(0, snowLength)) * pixels), amount: unit(snowAmount), hum: 0,
                humPhase: 0, luma: .init(x: 0.299, y: 0.587, z: 0.114), seed: .init(seed: Int32(bitPattern: seed), period: tick, stream: SeedStream.videoSnow.rawValue), start: 1)
            let level = Float(max(0, noise))
            let interference = VideoNoiseParameters(
                level: SIMD2(level, level * 0.35), length: max(1, 3 * pixels / 1080), link: unit(noiseLink), lines: count,
                seed: .init(seed: Int32(bitPattern: seed), period: tick, stream: SeedStream.videoNoise.rawValue))
            let record = TapeStaticRecord(
                density: density, snow: snowy, noise: interference, tracking: Float(max(0, tracking)), bleed: Float(max(0, chromaBleed)) * shortSide / 1080, headSwitch: unit(headSwitch),
                weave: Float(sin(context.time * 7)) * pixel * 0.4)
            return EffectDraw(
                MediaFunction.tape, record, images: [snowDensity.follows?.picture(in: size)?.image],
                reach: CGSize(width: CGFloat(record.tracking + record.headSwitch * shortSide + abs(record.weave) + record.bleed), height: 0))
        }
    }

    @MemberwiseInit(.public) public struct BlockGlitch: DrawnEffect {
        public var blockSize: CGFloat = 37.8
        public var displacement: CGFloat = 21.6
        public var density: Varying = Varying(0.18, follows: .clusters(), least: 0.2)
        public var seed: UInt32 = 0
        public var rate: Double = 12
        public var aspect: CGFloat = 1
        public var split: SIMD2<Float> = SIMD2(repeating: 1)
        public var corruption: CGFloat = 0
        public var stops: CGFloat = 4
        public var levels: Int = 3

        public var drivers: EffectDriver { .clock }
        public var withoutFlashes: Self { with { glitch in glitch.rate = 0 } }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let shortSide = size.shortSide
            let cell = Double(max(Float(context.pixelLength) / shortSide, Float(blockSize) / 1080))
            let scatter = Scatter(spacing: cell, size: Varying(cell / 2), density: density, evenness: 0.75, levels: levels, growth: 1, seed: seed)
            var blocks = scatter.record(at: context.time, stream: .glitch)
            blocks.elements.seed.period = context.period(rate)
            let record = BlockGlitchRecord(
                blocks: blocks, aspect: Float(max(aspect, 0.125)), displacement: Float(abs(displacement)) * shortSide / 1080, split: split, corruption: unit(corruption), stops: Float(max(0, stops)))
            let reach = record.displacement * max(1, abs(split.x), abs(split.y))
            return EffectDraw(MediaFunction.glitch, record, images: scatter.pictures(in: size), reach: CGSize(width: CGFloat(reach), height: 0))
        }
    }

    @MemberwiseInit(.public) public struct JPEGDegrade: DrawnEffect {
        public var quality: CGFloat = 0.75
        public var color: JPEGColorSpace = .yCbCr420
        public var generations: Int32 = 1

        private var rounds: Int32 { min(max(0, generations), 32) }
        private var percent: Int32 { Int32((min(max(quality.isNaN ? 0.05 : quality, 0.01), 1) * 100).rounded()) }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let block = color.minimumCodedUnit &- 1
            let record = JPEGParameters(quality: percent, color: color, generations: rounds, hasCodedSize: 0, width: 0, height: 0)
            return rounds > 0 ? EffectDraw(MediaFunction.jpeg, record, reach: CGSize(width: CGFloat(block.x) * context.pixelLength, height: CGFloat(block.y) * context.pixelLength)) : .unchanged
        }

        public func encode(
            source: any MTLTexture, image _: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            let authored = PixelEncoding(space: context.destination)
            switch rounds {
            case 0: try graph.encode(ImagePresentation.copy(source, into: destination, color: .init(from: authored, to: authored)))
            default:
                try destination.requireExtent(of: [source])
                let input = context.destination.stored(in: source.pixelFormat).displayEncoding
                let output = context.destination.stored(in: destination.pixelFormat).displayEncoding
                let encoded: DisplayEncoding = input.linear == .linearDisplayP3 ? .displayP3 : .srgb
                let stages = try session.resources(of: Self.self, for: (source.width, source.height, input != encoded, output != encoded), in: graph) { allocator throws(RenderingError) in
                    try [input != encoded, output != encoded].map { needed throws(RenderingError) in
                        needed ? try allocator.texture(width: source.width, height: source.height, pixelFormat: .rgba32Float, label: "JPEG.Codes") : nil
                    }
                }
                let codes = PixelEncoding(encoding: encoded, alpha: .premultiplied)
                let prepare = try stages[0].map { target throws(RenderingError) in [try ImagePresentation.copy(source, into: target, color: .init(from: authored, to: codes))] } ?? []
                let finish = try stages[1].map { decoded throws(RenderingError) in [try ImagePresentation.copy(decoded, into: destination, color: .init(from: codes, to: authored))] } ?? []
                let passes = try JPEGParameters(quality: percent, color: color, generations: rounds).passes(from: stages[0] ?? source, into: stages[1] ?? destination)
                try EffectLibrary.encode(prepare + passes + finish, into: &graph, label: "JPEG")
            }
        }
    }

    @MemberwiseInit(.public) public struct Dither: DrawnEffect {
        public var levels: CGFloat = 6
        public var spread: CGFloat = 0.85
        public var mode: DitherMode = .interleavedGradientNoise
        public var seed: UInt32 = 1
        public var rate: Double = 0
        public var thresholds: Image? = nil

        public var drivers: EffectDriver { rate > 0 ? .clock : [] }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let record = DitherRecord(levels: Float(max(2, levels)), spread: Float(min(max(spread, 0), 2)), seed: rate > 0 ? seed &+ context.period(rate) : seed)
            return EffectDraw(thresholds == nil ? mode.function : MediaFunction.blue, record, images: [thresholds])
        }
    }

    @MemberwiseInit(.public) public struct Halftone: DrawnEffect {
        public var pitch: CGFloat = 8
        public var separation: ImageHalftone.Separation = .monochrome(.init(radians: .pi / 4))
        public var paperColor: Color? = .white
        public var ink: Color = .black
        public var shape: HalftoneSpot = .round
        public var dotGain: CGFloat = 0.06
        public var blackReplacement: CGFloat = 1
        public var inkLimit: CGFloat = 3
        public var inkGamma: Float = 1

        public var authoredColors: Set<Color> { .stated(paperColor, ink) }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let step = max(1, Float(pitch) * size.shortSide / Float(context.pixelLength) / 1080)
            let plates: (code: HalftoneSeparation, cyan: ImageHalftone.Plate, magenta: ImageHalftone.Plate, yellow: ImageHalftone.Plate, key: ImageHalftone.Plate) =
                switch separation {
                case .monochrome(let key): (.monochrome, key, key, key, key)
                case .process(let cyan, let magenta, let yellow, let key): (.process, cyan, magenta, yellow, key)
                }
            let luma = Gamut.sRGB.luminanceWeights
            let record = HalftonePlates(
                cyan: plates.cyan.frame(pitch: step), magenta: plates.magenta.frame(pitch: step), yellow: plates.yellow.frame(pitch: step), key: plates.key.frame(pitch: step),
                luminance: .init(x: luma.x, y: luma.y, z: luma.z), crossOnset: 1, spot: shape, separation: plates.code, dotGain: Float(min(max(0, dotGain), 0.25)),
                blackReplacement: unit(blackReplacement), inkLimit: Float(min(max(1, inkLimit), 4)), inkGamma: inkGamma.isFinite && inkGamma > 0 ? inkGamma : 1, centerOffset: .zero)
            return EffectDraw(MediaFunction.halftone, record, colors: [context.resolveRGBA(ink), paperColor.map(context.resolveRGBA) ?? .zero])
        }
    }

    @MemberwiseInit(.public) public struct Mosaic: DrawnEffect {
        public var blockSize: CGFloat = 24
        public var bevel: CGFloat = 0
        public var groutWidth: CGFloat = 0
        public var grout: Color = .black
        public var light: Angle = .degrees(-45)

        public var authoredColors: Set<Color> { [grout] }

        private func record(shortSide: Float, pixel: Float) -> MosaicRecord {
            let share = shortSide / 1080
            let direction = SIMD2(Float(cos(light.radians)), Float(sin(light.radians))) * 0.65
            return MosaicRecord(block: max(pixel, Float(blockSize) * share), grout: Float(max(0, groutWidth)) * share, bevel: Float(max(0, bevel)) * share, light: direction)
        }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let record = record(shortSide: size.shortSide, pixel: Float(context.pixelLength))
            return EffectDraw(MediaFunction.mosaic, record, colors: [context.resolveRGBA(grout)], reach: .square(record.block))
        }

        public func encode(
            source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session _: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            let stored = context.destination.stored(in: source.pixelFormat).displayEncoding
            try stored.linear == stored
                ? lay(source, into: destination, context: context, graph: &graph)
                : draw(in: context.size(of: destination), context: context, budget: budget).encode(source: source, destination: destination, context: context, into: &graph, image: image)
        }

        private func lay(_ source: any MTLTexture, into destination: any MTLTexture, context: EffectContext, graph: inout PassGraph) throws(RenderingError) {
            let record = record(shortSide: Float(min(source.width, source.height)), pixel: 1)
            let finish = MosaicFinish(grout: record.grout, bevel: record.bevel, light: record.light)
            let joint = EffectContext.convertLinearDisplayP3(context.resolveRGBA(grout), to: context.destination.stored(in: destination.pixelFormat))
            try EffectLibrary.encode(try ImageMosaic.grid(cell: SIMD2(repeating: record.block), finish: finish, grout: joint).passes(from: source, into: destination), into: &graph, label: "Mosaic")
        }
    }

    @MemberwiseInit(.public) public struct ASCIIMosaic: DrawnEffect {
        public var cellSize: CGFloat = 1080 / 29
        public var foregroundTint: Color? = nil
        public var tintOpacity: CGFloat = 0.35
        public var background: Color? = .black.opacity(0.65)
        public var followEdges: CGFloat = 0

        public var authoredColors: Set<Color> { .stated(foregroundTint, background) }

        private func pitch(shortSide: Float, pixel: Float) -> Float { max(pixel, Float(cellSize) * shortSide / 1080) }

        private func colors(in context: EffectContext) -> [SIMD4<Float>] {
            [context.resolveColor(foregroundTint, fallback: \.accent, opacity: foregroundTint == nil ? 1 : min(max(tintOpacity, 0), 1)), background.map(context.resolveRGBA) ?? .zero]
        }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let record = GlyphMosaicRecord(pitch: pitch(shortSide: size.shortSide, pixel: Float(context.pixelLength)), follow: unit(followEdges), tinted: foregroundTint == nil ? 0 : 1)
            let atlas = MediaEffect.glyphs.map { Image(decorative: $0, scale: 1) }
            return EffectDraw(MediaFunction.glyphs, record, colors: colors(in: context), images: [atlas], reach: .square(1.5 * record.pitch))
        }

        public func encode(
            source: any MTLTexture, image _: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            let glyphs: CGImage
            switch MediaEffect.glyphs {
            case let image?: glyphs = image
            case nil: throw .unmet(.requiredInput)
            }
            let atlas = try session.resources(of: Self.self, for: (glyphs.width, glyphs.height), in: graph) { allocator throws(RenderingError) -> any MTLTexture in
                let texture = try RenderingError.bridging(as: RenderingError.renderFailed) {
                    try MTKTextureLoader(device: session.device).newTexture(cgImage: glyphs, options: [.SRGB: false, .textureUsage: MTLTextureUsage.shaderRead.rawValue])
                }
                allocator.track(texture)
                return texture
            }
            let palette = colors(in: context).map { color in EffectDraw.stored(color, in: context, for: destination.pixelFormat) }
            let luma = Gamut.sRGB.luminanceWeights
            let settings = GlyphTiles(
                luminance: .init(x: luma.x, y: luma.y, z: luma.z), coloring: foregroundTint == nil ? .input : .text, saturation: 0, jitter: 0, side: UInt32(atlas.height),
                seed: .init(seed: 0, period: 0, stream: SeedStream.glyphCells.rawValue), alignment: .init())
            let effect = try ImageMosaic.glyphs(
                atlas: atlas, glyphCount: atlas.width / atlas.height, cell: SIMD2(repeating: pitch(shortSide: Float(min(source.width, source.height)), pixel: 1)),
                colors: ImageColorTable(palette, on: atlas.device), settings: settings, followEdges: unit(followEdges))
            try EffectLibrary.encode(try effect.passes(from: source, into: destination), into: &graph, label: "Glyphs")
        }
    }

    fileprivate static let glyphs: CGImage? = {
        let side = 32
        let width = CGFloat(side)
        let space = CGColorSpaceCreateDeviceRGB()
        let format = CGBitmapInfo(alpha: .premultipliedLast, byteOrder: .order32Big)
        func sheet(_ count: Int) -> CGContext? { unsafe CGContext(data: nil, width: side * count, height: side, bitsPerComponent: UInt8.bitWidth, bytesPerRow: 0, space: space, bitmapInfo: format) }
        return CTFontCreateUIFontForLanguage(.userFixedPitch, width * 0.9, nil).flatMap { font in
            let tiles = " .:-=+*#%@".utf16.compactMap { code -> (CGImage, Int)? in
                sheet(1).flatMap { context in
                    var character = code
                    var glyph = CGGlyph.zero
                    let present = unsafe CTFontGetGlyphsForCharacters(font, &character, &glyph, 1)
                    let path = present ? CTFontCreatePathForGlyph(font, glyph, nil) : nil
                    path.map { shape in
                        let bounds = shape.boundingBoxOfPath
                        context.translateBy(x: width / 2 - bounds.midX, y: width / 2 - bounds.midY)
                        context.setFillColor(CGColor(gray: 1, alpha: 1))
                        context.addPath(shape)
                        context.fillPath()
                    }
                    return context.makeImage().flatMap { image in
                        unsafe context.data.map { base in
                            let bytes = unsafe base.assumingMemoryBound(to: UInt8.self)
                            let ink = (0..<side).reduce(0) { total, row in total + (0..<side).reduce(0) { sum, column in sum + Int(unsafe bytes[row * context.bytesPerRow + 4 * column + 3]) } }
                            return (image, ink)
                        }
                    }
                }
            }.sorted { left, right in left.1 < right.1 }
            return tiles.isEmpty
                ? nil
                : sheet(tiles.count).flatMap { atlas in
                    tiles.enumerated().forEach { index, tile in atlas.draw(tile.0, in: CGRect(x: CGFloat(index) * width, y: 0, width: width, height: width)) }
                    return atlas.makeImage()
                }
        }
    }()
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func unit(_ value: CGFloat) -> Float { Float(min(max(value, 0), 1)) }

extension CGSize { fileprivate var shortSide: Float { Float(max(1, min(width, height))) } }

extension EffectContext {
    fileprivate func period(_ rate: Double) -> UInt32 {
        let duration = Double(UInt64(UInt32.max) + 1)
        let wrapped = floor(time * max(0, rate)).truncatingRemainder(dividingBy: duration)
        return wrapped.isFinite ? UInt32(wrapped < 0 ? duration + wrapped : wrapped) : 0
    }
}

extension SurfaceEffect where Self == MediaEffect.Grain { public static var grain: Self { Self() } }
extension SurfaceEffect where Self == MediaEffect.Damage { public static var damage: Self { Self() } }
extension SurfaceEffect where Self == MediaEffect.CRTRaster { public static var crtRaster: Self { Self() } }
extension SurfaceEffect where Self == MediaEffect.VHSStatic { public static var vhsStatic: Self { Self() } }
extension SurfaceEffect where Self == MediaEffect.BlockGlitch { public static var blockGlitch: Self { Self() } }
extension SurfaceEffect where Self == MediaEffect.JPEGDegrade { public static var jpegDegrade: Self { Self() } }
extension SurfaceEffect where Self == MediaEffect.Dither { public static var dither: Self { Self() } }
extension SurfaceEffect where Self == MediaEffect.Halftone { public static var halftone: Self { Self() } }
extension SurfaceEffect where Self == MediaEffect.Mosaic { public static var mosaic: Self { Self() } }
extension SurfaceEffect where Self == MediaEffect.ASCIIMosaic { public static var asciiMosaic: Self { Self() } }
