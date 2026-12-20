internal import Color
public import CoreGraphics
internal import CoreText
internal import EffectsLayout
public import ImagingLayout
internal import Interface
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

// --- [MODELS] --------------------------------------------------------------------------

public enum MediaEffect: DrawnEffect {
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

    case grain(
        amount: CGFloat = 0.08, grainSize: CGFloat = 1, chromatic: CGFloat = 0.35, seed: UInt32 = 0, rate: Double = 24, layers: SIMD3<Float> = SIMD3(0.75, 0.85, 1.15),
        weights: SIMD3<Float> = SIMD3(1, 0.8, 0.35), shadowEdge: Float = 0.09, midtoneSpan: Float = 0.41, highlightSpan: Float = 0.5, window: FilmWindow? = nil)
    case damage(
        gateWeave: CGFloat = 0.0006, flicker: CGFloat = 0.03, scratches: CGFloat = 1, seed: UInt32 = 0, rate: Double = 18, flickerRate: Double = 12, weaveRate: Double = 3,
        scratchWidth: CGFloat = 1.25 / 1080, scratchWander: CGFloat = 0.002, scratchRun: Double = 2, scratchRate: Double = 1.2, scratchOpacity: CGFloat = 0.22, hairCount: CGFloat = 0,
        hairWidth: CGFloat = 2 / 1080, hairLength: CGFloat = 150 / 1080, hairCurl: CGFloat = 1, hairRate: Double = 2.4, gate: CGFloat = 0.12,
        specks: Scatter = .init(spacing: 0.035, size: 0.0012, density: 0.004, brightness: -0.5, growth: 0.8, life: 1 / 24),
        dirt: Scatter = .init(spacing: 0.09, size: 0.003, density: 0.012, brightness: -1, growth: 1, life: 0.18, seed: 1),
        blotches: Scatter = .init(spacing: 0.4, size: 0.02, density: 0.12, brightness: -2, growth: 1, life: 0.6, seed: 2), window: FilmWindow? = nil)
    case crtRaster(
        curvature: CGFloat = 0, scanlineStrength: CGFloat = 0.55, maskStrength: CGFloat = 0.22, scanlineCount: CGFloat = 480, triads: Int? = nil, fade: CGFloat = 0, sweepRate: Double = 60_000 / 1001,
        misalignment: SIMD3<Float> = .zero, interlaced: Bool = false, phosphorGap: CGFloat = 0.16)
    case vhsStatic(
        tracking: CGFloat = 0, chromaBleed: CGFloat = 4.5, snowAmount: CGFloat = 0.25, seed: UInt32 = 0, rate: Double = 60_000 / 1001, snowDensity: Varying = 0.003, snowLength: CGFloat = 72 / 1080,
        noise: CGFloat = 0.03, noiseLink: CGFloat = 0.6, headSwitch: CGFloat = 0.025, lines: Int = 480)
    case blockGlitch(
        blockSize: CGFloat = 37.8, displacement: CGFloat = 21.6, density: Varying = Varying(0.18, follows: .clusters(), least: 0.2), seed: UInt32 = 0, rate: Double = 12, aspect: CGFloat = 1,
        split: SIMD2<Float> = SIMD2(repeating: 1), corruption: CGFloat = 0, stops: CGFloat = 4, levels: Int = 3)
    case jpegDegrade(quality: CGFloat = 0.75, color: JPEGColorSpace = .yCbCr420, generations: Int32 = 1)
    case dither(levels: CGFloat = 6, spread: CGFloat = 0.85, mode: DitherMode = .interleavedGradientNoise, seed: UInt32 = 1, rate: Double = 0, thresholds: Image? = nil)
    case halftone(
        pitch: CGFloat = 8, separation: ImageHalftone.Separation = .monochrome(.init(radians: .pi / 4)), paperColor: Color? = .white, ink: Color = .black, shape: HalftoneSpot = .round,
        dotGain: CGFloat = 0.06, blackReplacement: CGFloat = 1, inkLimit: CGFloat = 3, inkGamma: Float = 1)
    case mosaic(blockSize: CGFloat = 24, bevel: CGFloat = 0, groutWidth: CGFloat = 0, grout: Color = .black, light: Angle = .degrees(-45))
    case asciiMosaic(cellSize: CGFloat = 1080 / 29, foregroundTint: Color? = nil, tintOpacity: CGFloat = 0.35, background: Color? = .black.opacity(0.65), followEdges: CGFloat = 0)

    public var drivers: EffectDriver {
        switch self {
        case .grain(_, _, _, _, let rate, _, _, _, _, _, _): rate > 0 ? .clock : []
        case .damage, .vhsStatic, .blockGlitch: .clock
        case .crtRaster(_, let scanlines, _, _, _, let fade, let rate, _, let interlaced, _): rate > 0 && (fade > 0 || (interlaced && scanlines > 0)) ? .clock : []
        case .dither(_, _, _, _, let rate, _): rate > 0 ? .clock : []
        case .jpegDegrade, .halftone, .mosaic, .asciiMosaic: []
        }
    }

    public var authoredColors: Set<Color> {
        switch self {
        case .halftone(_, _, let paper, let ink, _, _, _, _, _): Set([paper, ink].compactMap(\.self))
        case .mosaic(_, _, _, let grout, _): [grout]
        case .asciiMosaic(_, let tint, _, let background, _): Set([tint, background].compactMap(\.self))
        case .grain, .damage, .crtRaster, .vhsStatic, .blockGlitch, .jpegDegrade, .dither: []
        }
    }

    // --- [DRAWING]

    public func draw(in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
        let scale = Float(budget.sampleScale)
        let shortSide = Float(max(1, min(size.width, size.height)))
        let pixel = Float(context.pixelLength)
        let pixels = shortSide / pixel
        let time = context.time
        let period = { (rate: Double) in Self.period(at: time, rate: rate) }
        let square: (Float) -> CGSize = { side in CGSize(width: CGFloat(side), height: CGFloat(side)) }
        switch self {
        case .grain(let amount, let grainSize, let chromatic, let seed, let rate, let layers, let weights, let shadowEdge, let midtoneSpan, let highlightSpan, let window):
            let deviation = Float(max(0, amount))
            let chroma = Self.unit(chromatic)
            let separate = deviation * chroma.squareRoot()
            let radii = layers * (Float(max(0, grainSize)) / 1080)
            let luma = PerceptualColor.rec709LuminanceWeightsFloat
            let record = GrainParameters(
                draws: .init(), mix: SIMD4(separate, separate, separate, deviation * (1 - chroma).squareRoot()), luminance: .init(x: luma.x, y: luma.y, z: luma.z), shadows: weights.x,
                midtones: weights.y, highlights: weights.z, slopes: SIMD2(1 / max(shadowEdge, .ulpOfOne), 1 / max(highlightSpan, .ulpOfOne)), onset: shadowEdge + midtoneSpan,
                sizes: .init(x: radii.x, y: radii.y, z: radii.z), seed: .init(seed: Int32(bitPattern: seed), period: period(rate), stream: SeedStream.filmGrain.rawValue),
                window: window.map { .init(start: $0.centerOffset, shortSide: $0.shortSide) } ?? .init())
            return EffectDraw(MediaFunction.grain, record)
        case .damage(
            let gateWeave, let flicker, let scratches, let seed, let rate, let flickerRate, let weaveRate, let scratchWidth, let scratchWander, let scratchRun, let scratchRate, let scratchOpacity,
            let hairCount, let hairWidth, let hairLength, let hairCurl, let hairRate, let gate, let specks, let dirt, let blotches, let window):
            let markPeriod = period(4)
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
            let filmPixels = window?.shortSide ?? pixels
            let marks = FilmDamageMarks(
                specks: speckMarks, dirt: dirtMarks, blotches: blotchMarks, scratches: mark(0.7), scratchCount: Float(max(0, scratches)), scratchWidth: Float(max(0, scratchWidth)) * filmPixels,
                scratchDrift: Float(time * max(0, scratchRate)), hairs: mark(0), hairCount: Float(max(0, hairCount)), hairWidth: Float(max(0, hairWidth)) * filmPixels,
                hairLength: Float(max(0, hairLength)) * filmPixels, hairCurl: Float(hairCurl), hairDrift: Float(time * max(0, hairRate)), strandOctaves: fine,
                wander: Float(max(0, scratchWander)) * filmPixels, scratchRun: Float(time / max(0.001, scratchRun)), opacity: Self.unit(scratchOpacity), gate: Float(max(0, gate)) * filmPixels,
                window: window.map { SIMD4(Float($0.origin.x), Float($0.origin.y), Float($0.extent.x), Float($0.extent.y)) } ?? .zero)
            let motion = max(0, gateWeave) * CGFloat(filmPixels * pixel)
            let turn = time * max(0, weaveRate)
            let offset = Float(motion) * SIMD2(Float(sin(turn + Double(seed))), Float(sin(turn * 0.73 - Double(seed))) / 2)
            let flutter = FlickerGain(
                depth: Float(max(0, flicker)), position: Float(time * max(0, flickerRate)), octaves: fine,
                seed: .init(seed: Int32(bitPattern: seed), period: 0, stream: SeedStream.filmFlicker.rawValue))
            let record = FilmDamageRecord(specks: small, dirt: dust, blotches: large, marks: marks, flutter: flutter, weave: offset)
            return EffectDraw(MediaFunction.damage, record, images: specks.pictures + dirt.pictures + blotches.pictures, reach: square(Float(motion)))
        case .crtRaster(let curvature, let scanlineStrength, let maskStrength, let scanlineCount, let triads, let fade, let sweepRate, let miss, let interlaced, let phosphorGap):
            let width = Float(size.width) / pixel
            let height = Float(size.height) / pixel
            let pitch = max(4, triads.map { width / Float(max(1, $0)) } ?? pixels * 8 / 1080)
            let sweep = time * max(0, sweepRate)
            let maxLines = min(CGFloat(Int32.max), CGFloat(max(1, height / 2)))
            let raster = VideoRasterParameters(
                lines: Int32(min(max(1, scanlineCount), maxLines)), interlaced: interlaced ? 1 : 0, count: Int64(period(sweepRate)), beam: SIMD2(1, 1),
                mask: PhosphorMaskParameters(gap: min(Self.unit(phosphorGap), Float(1).nextDown), period: SIMD2(1, 2)), pitch: pitch, strength: Self.unit(maskStrength),
                depth: Self.unit(scanlineStrength), misalignment: .init(x: miss.x, y: miss.y, z: miss.z), fade: Float(max(0, fade)), sweep: sweep.isFinite ? Float(sweep - floor(sweep)) : 0)
            let record = PhosphorRecord(raster: raster, curvature: Float(min(max(curvature, 0), 0.5)))
            return EffectDraw(MediaFunction.phosphor, record, reach: CGSize(width: size.width * CGFloat(record.curvature), height: size.height * CGFloat(record.curvature)))
        case .vhsStatic(let tracking, let chromaBleed, let snowAmount, let seed, let rate, let snowDensity, let snowLength, let noise, let noiseLink, let headSwitch, let lineCount):
            let lines = Int32(min(max(1, lineCount), 16_384))
            let tick = period(rate)
            let spacing = Float(max(0, snowLength)) * pixels
            let density = snowDensity.record(at: time)
            let snowy = VideoSnowParameters(
                density: .init(coverage: .init(), value: density.value, least: density.least), lines: lines, length: max(1, spacing), amount: Self.unit(snowAmount), hum: 0, humPhase: 0,
                luma: .init(x: 0.299, y: 0.587, z: 0.114), seed: .init(seed: Int32(bitPattern: seed), period: tick, stream: SeedStream.videoSnow.rawValue), start: 1)
            let level = Float(max(0, noise))
            let interference = VideoNoiseParameters(
                level: SIMD2(level, level * 0.35), length: max(1, 3 * pixels / 1080), link: Self.unit(noiseLink), lines: lines,
                seed: .init(seed: Int32(bitPattern: seed), period: tick, stream: SeedStream.videoNoise.rawValue))
            let record = TapeStaticRecord(
                density: density, snow: snowy, noise: interference, tracking: Float(max(0, tracking)), bleed: Float(max(0, chromaBleed)) * shortSide / 1080 * scale, headSwitch: Self.unit(headSwitch),
                weave: Float(sin(time * 7)) * pixel * 0.4)
            return EffectDraw(
                MediaFunction.tape, record, images: [snowDensity.follows?.picture?.image],
                reach: CGSize(width: CGFloat(record.tracking + record.headSwitch * shortSide + abs(record.weave) + record.bleed), height: 0))
        case .blockGlitch(let blockSize, let displacement, let density, let seed, let rate, let aspect, let split, let corruption, let stops, let levels):
            let cell = Double(max(1 / pixels, Float(blockSize) / 1080))
            let scatter = Scatter(spacing: cell, size: Varying(cell / 2), density: density, evenness: 0.75, levels: levels, growth: 1, seed: seed)
            var blocks = scatter.record(at: time, stream: .glitch)
            blocks.elements.seed.period = period(rate)
            let record = BlockGlitchRecord(
                blocks: blocks, aspect: Float(max(aspect, 0.125)), displacement: Float(abs(displacement)) * shortSide / 1080 * scale, split: split, corruption: Self.unit(corruption),
                stops: Float(max(0, stops)))
            let reach = record.displacement * max(1, abs(split.x), abs(split.y))
            return EffectDraw(MediaFunction.glitch, record, images: scatter.pictures, reach: CGSize(width: CGFloat(reach), height: 0))
        case .jpegDegrade(let quality, let color, let generations) where generations > 0:
            let unit = color.minimumCodedUnit &- 1
            let reach = CGSize(width: CGFloat(unit.x) * CGFloat(pixel), height: CGFloat(unit.y) * CGFloat(pixel))
            let record = JPEGParameters(quality: Self.percent(quality), color: color, generations: generations, hasCodedSize: 0, width: 0, height: 0)
            return EffectDraw(MediaFunction.jpeg, record, reach: reach)
        case .jpegDegrade: return .unchanged
        case .dither(let levels, let spread, let mode, let seed, let rate, let thresholds):
            return EffectDraw(
                thresholds == nil ? mode.function : MediaFunction.blue,
                DitherRecord(levels: Float(max(2, levels)), spread: Float(min(max(spread, 0), 2)), seed: rate > 0 ? seed &+ period(rate) : seed), images: [thresholds])
        case .halftone(let pitch, let separation, let paper, let ink, let shape, let dotGain, let black, let limit, let gamma):
            let step = max(1, Float(pitch) * pixels / 1080)
            let plates: (code: HalftoneSeparation, cyan: ImageHalftone.Plate, magenta: ImageHalftone.Plate, yellow: ImageHalftone.Plate, key: ImageHalftone.Plate) =
                switch separation {
                case .monochrome(let key): (.monochrome, key, key, key, key)
                case .process(let cyan, let magenta, let yellow, let key): (.process, cyan, magenta, yellow, key)
                }
            let luma = PerceptualColor.rec709LuminanceWeightsFloat
            let record = HalftonePlates(
                cyan: plates.cyan.frame(pitch: step), magenta: plates.magenta.frame(pitch: step), yellow: plates.yellow.frame(pitch: step), key: plates.key.frame(pitch: step),
                luminance: .init(x: luma.x, y: luma.y, z: luma.z), crossOnset: 1, spot: shape, separation: plates.code, dotGain: Float(min(max(0, dotGain), 0.25)), blackReplacement: Self.unit(black),
                inkLimit: Float(min(max(1, limit), 4)), inkGamma: gamma.isFinite && gamma > 0 ? gamma : 1, centerOffset: .zero)
            return EffectDraw(MediaFunction.halftone, record, colors: [context.resolveRGBA(ink), paper.map(context.resolveRGBA) ?? .zero])
        case .mosaic(let blockSize, let bevel, let groutWidth, let grout, let light):
            let unit = shortSide / 1080
            let direction = SIMD2(Float(cos(light.radians)), Float(sin(light.radians))) * 0.65
            let record = MosaicRecord(block: max(pixel, Float(blockSize) * unit), grout: Float(max(0, groutWidth)) * unit, bevel: Float(max(0, bevel)) * unit, light: direction)
            return EffectDraw(MediaFunction.mosaic, record, colors: [context.resolveRGBA(grout)], reach: square(record.block))
        case .asciiMosaic(let cellSize, let foregroundTint, let tintOpacity, let background, let follow):
            let record = GlyphMosaicRecord(pitch: max(pixel, Float(cellSize) * shortSide / 1080), follow: Self.unit(follow))
            let colors = [context.resolveColor(foregroundTint, fallback: \.accent, opacity: foregroundTint == nil ? 0 : min(max(tintOpacity, 0), 1)), background.map(context.resolveRGBA) ?? .zero]
            let atlas = Self.glyphs.map { Image(decorative: $0, scale: 1) }
            return EffectDraw(MediaFunction.glyphs, record, colors: colors, images: [atlas], reach: square(1.5 * record.pitch))
        }
    }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) { try encode(source: source, image: nil, destination: destination, context: context, budget: budget, session: session, into: &graph) }

    public func encode(source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, into graph: inout PassGraph) throws(RenderingError)
    { try encode(source: source, image: image, destination: destination, context: context, budget: budget, session: ComputeEffectSession(device: graph.commandQueue.device), into: &graph) }

    private func encode(
        source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        switch self {
        case .jpegDegrade(let quality, let color, let generations) where generations > 0:
            try destination.validateWrite(inputs: [source], device: graph.commandQueue.device)
            let input = context.destination.stored(in: source.pixelFormat).displayEncoding
            let output = context.destination.stored(in: destination.pixelFormat).displayEncoding
            let encoded: DisplayEncoding = input.linear == .linearDisplayP3 ? .displayP3 : .srgb
            let stages = try session.resources(of: JPEGParameters.self, for: (source.width, source.height, input != encoded, output != encoded), in: graph) { allocator throws(RenderingError) in
                try [input != encoded, output != encoded].map { needed throws(RenderingError) in
                    needed ? try allocator.texture(width: source.width, height: source.height, pixelFormat: .rgba32Float, label: "JPEG.Codes") : nil
                }
            }
            let stored = stages[0] ?? source
            let decoded = stages[1] ?? destination
            let codes = PixelEncoding(encoding: encoded, alpha: .premultiplied)
            let authored = PixelEncoding(space: context.destination)
            let prepare = try stages[0].map { target throws(RenderingError) in [try ImagePresentation.copy(source, into: target, color: .init(from: authored, to: codes))] } ?? []
            let finish = try stages[1].map { source throws(RenderingError) in [try ImagePresentation.copy(source, into: destination, color: .init(from: codes, to: authored))] } ?? []
            let pass = try ImageFinish.jpeg(quality: Self.percent(quality), color: color, generations: generations).pass(from: stored, into: decoded)
            try EffectLibrary.encode(prepare + [pass] + finish, into: &graph, label: "JPEG")
        case .jpegDegrade:
            let encoding = PixelEncoding(space: context.destination)
            try graph.encode(ImagePresentation.copy(source, into: destination, color: .init(from: encoding, to: encoding)))
        case .mosaic(let block, let bevel, let groutWidth, let grout, let angle)
        where context.destination.stored(in: source.pixelFormat).displayEncoding.linear == context.destination.stored(in: source.pixelFormat).displayEncoding:
            let unit = Float(min(source.width, source.height)) / 1080
            let pitch = max(1, Float(block) * unit)
            let direction = SIMD2(Float(cos(angle.radians)), Float(sin(angle.radians))) * 0.65
            let finish = MosaicFinish(grout: Float(max(0, groutWidth)) * unit, bevel: Float(max(0, bevel)) * unit, light: direction)
            let joint = EffectContext.convertLinearDisplayP3(context.resolveRGBA(grout), to: context.destination.stored(in: destination.pixelFormat))
            let passes = try ImageMosaic.grid(cell: SIMD2(repeating: pitch), finish: finish, grout: joint).passes(from: source, into: destination)
            try EffectLibrary.encode(passes, into: &graph, label: "Mosaic")
        case .asciiMosaic(let size, let foreground, let opacity, let background, let follow):
            let glyphs: CGImage
            switch Self.glyphs {
            case let image?: glyphs = image
            case nil: throw .init(.unmet(.requiredInput))
            }
            let atlas = try session.resources(of: GlyphMosaicRecord.self, for: (glyphs.width, glyphs.height), in: graph) { allocator throws(RenderingError) -> any MTLTexture in
                let texture = try RenderingError.bridging(as: RenderingError.Reason.renderFailed) {
                    try MTKTextureLoader(device: session.device).newTexture(cgImage: glyphs, options: [.SRGB: false, .textureUsage: MTLTextureUsage.shaderRead.rawValue])
                }
                allocator.track(texture)
                return texture
            }
            let pitch = max(1, Float(size) * Float(min(source.width, source.height)) / 1080)
            let palette = [context.resolveColor(foreground, fallback: \.accent, opacity: foreground == nil ? 1 : min(max(opacity, 0), 1)), background.map(context.resolveRGBA) ?? .zero].map { color in
                EffectDraw.stored(color, in: context, for: destination.pixelFormat)
            }
            let colors = try ImageColorTable(palette, on: atlas.device)
            let luma = PerceptualColor.rec709LuminanceWeightsFloat
            let settings = GlyphTiles(
                luminance: .init(x: luma.x, y: luma.y, z: luma.z), coloring: foreground == nil ? .input : .text, saturation: 0, jitter: 0, side: UInt32(atlas.height),
                seed: .init(seed: 0, period: 0, stream: SeedStream.glyphCells.rawValue), alignment: .init())
            let effect = ImageMosaic.glyphs(atlas: atlas, glyphCount: atlas.width / atlas.height, cell: SIMD2(repeating: pitch), colors: colors, settings: settings, followEdges: Self.unit(follow))
            try EffectLibrary.encode(try effect.passes(from: source, into: destination), into: &graph, label: "Glyphs")
        case .grain, .damage, .crtRaster, .vhsStatic, .blockGlitch, .dither, .halftone, .mosaic:
            try draw(in: context.size(of: destination), context: context, budget: budget).encode(source: source, destination: destination, context: context, into: &graph, image: image)
        }
    }

    private static func percent(_ quality: CGFloat) -> Int32 {
        let held = min(max(quality.isNaN ? 0.05 : quality, 0.01), 1)
        return Int32((held * 100).rounded())
    }

    private static func period(at time: Double, rate: Double) -> UInt32 {
        let duration = Double(UInt64(UInt32.max) + 1)
        let clock = floor(time * max(0, rate))
        let wrapped = clock.truncatingRemainder(dividingBy: duration)
        return wrapped.isFinite ? UInt32(wrapped < 0 ? duration + wrapped : wrapped) : 0
    }

    private static func unit(_ value: CGFloat) -> Float { Float(min(max(value, 0), 1)) }

    private static let glyphs: CGImage? = {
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
