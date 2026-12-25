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
    case dispersed = "dither_dispersed"
    case white = "dither_white"
    case blue = "dither_blue"
    case mask = "dither_mask"
    case halftone = "halftone_screen"
    case mosaic
    case glyphs = "glyph_mosaic"

    var usage: Shader.UsageType {
        switch self {
        case .grain, .dispersed, .white, .blue, .mask, .halftone: .colorEffect
        case .damage, .phosphor, .tape, .glitch, .jpeg, .mosaic, .glyphs: .layerEffect
        }
    }
}

public enum MediaEffect: DrawnEffect {
    public struct FilmWindow: Equatable, Sendable {
        public let extent: SIMD2<Int>
        public let origin: SIMD2<Int>

        public init(extent: SIMD2<Int>, origin: SIMD2<Int> = .zero) throws(RenderingError) {
            try RenderingError.require((0..<2).allSatisfy { extent[$0] > 0 && origin[$0] >= 0 && origin[$0] < extent[$0] }, .region)
            self.extent = extent
            self.origin = origin
        }
    }

    public enum DitherMode: Hashable, Sendable {
        case dispersed(doublings: Int = 2)
        case blueNoise
        case whiteNoise

        fileprivate var function: MediaFunction {
            switch self {
            case .dispersed: .dispersed
            case .blueNoise: .blue
            case .whiteNoise: .white
            }
        }

        fileprivate var doublings: UInt32 {
            switch self {
            case .dispersed(let doublings): UInt32(clamping: doublings)
            case .blueNoise, .whiteNoise: 0
            }
        }
    }

    case grain(stock: FilmStockCode = .vision3Daylight250, amount: CGFloat = 1, filmWidth: CGFloat = 24.89, chromatic: CGFloat = 1, seed: UInt32 = 0, rate: Double = 24, window: FilmWindow? = nil)
    case damage(
        marks: [FilmMarks] = [.dust, .lint, .scratches, .abrasion], stock: FilmStockCode = .vision2383, filmWidth: CGFloat = 24.89, framePitch: CGFloat = 19, gateWeave: CGFloat = 0.0006,
        flicker: CGFloat = 0.03, seed: UInt32 = 0, rate: Double = 18, flickerRate: Double = 12, weaveRate: Double = 3, window: FilmWindow? = nil)
    case crtRaster(
        curvature: CGFloat = 0, scanlineStrength: CGFloat = 0.55, maskStrength: CGFloat = 0.22, scanlineCount: CGFloat = 480, triads: Int? = nil, fade: CGFloat = 0, sweepRate: Double = 60_000 / 1001,
        misalignment: SIMD3<Float> = .zero, interlaced: Bool = false, phosphorGap: CGFloat = 0.16)
    case vhsStatic(
        tracking: CGFloat = 0, chromaBleed: CGFloat = 4.5, snowAmount: CGFloat = 0.25, seed: UInt32 = 0, rate: Double = 60_000 / 1001, snowDensity: Varying = 0.003, snowLength: CGFloat = 72 / 1080,
        noise: CGFloat = 0.03, noiseLink: CGFloat = 0.6, headSwitch: CGFloat = 0.025, lines: Int = 480)
    case blockGlitch(
        blockSize: CGFloat = 37.8, displacement: CGFloat = 21.6, density: Varying = Varying(0.18, follows: .clusters(), least: 0.2), seed: UInt32 = 0, rate: Double = 12, aspect: CGFloat = 1,
        split: SIMD2<Float> = SIMD2(repeating: 1), corruption: CGFloat = 0, stops: CGFloat = 4, levels: Int = 3)
    case jpegDegrade(quality: CGFloat = 0.75, color: JPEGColorSpace = .yCbCr420, generations: Int = 1)
    case dither(levels: CGFloat = 6, spread: CGFloat = 0.85, mode: DitherMode = .blueNoise, seed: UInt32 = 1, rate: Double = 0, thresholds: Image? = nil)
    case halftone(
        pitch: CGFloat = 8, separation: ImageHalftone.Separation = .monochrome(.init(radians: .pi / 4)), paperColor: Color? = .white, ink: Color = .black, shape: HalftoneSpot = .round,
        dotGain: CGFloat = 0.06, blackReplacement: CGFloat = 1, inkLimit: CGFloat = 3, inkGamma: Float = 1)
    case mosaic(blockSize: CGFloat = 24, bevel: CGFloat = 0, groutWidth: CGFloat = 0, grout: Color = .black, light: Angle = .degrees(-45))
    case asciiMosaic(cellSize: CGFloat = 1080 / 29, foregroundTint: Color? = nil, tintOpacity: CGFloat = 0.35, background: Color? = .black.opacity(0.65), followEdges: CGFloat = 0)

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

    public var drivers: EffectDriver {
        switch self {
        case .grain(_, _, _, _, _, let rate, _): rate > 0 ? .clock : []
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

    private static func unit(_ value: CGFloat) -> Float { Float(min(max(value, 0), 1)) }

    private static func percent(_ quality: CGFloat) -> Int32 {
        let held = min(max(quality.isNaN ? 0.05 : quality, 0.01), 1)
        return Int32((held * 100).rounded())
    }

    // --- [DRAWING]

    public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] {
        let pass = EffectPass.inline { size in inlinePass(in: size, context: context, budget: budget) }
        return switch self {
        case .jpegDegrade(_, _, let generations): Array(repeating: pass, count: min(max(1, generations), Int(JPEGLimit.generations.rawValue)))
        default: [pass]
        }
    }

    public func draw(in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
        let scale = Float(budget.sampleScale)
        let shortSide = Float(max(1, min(size.width, size.height)))
        let pixel = Float(context.pixelLength)
        let pixels = shortSide / pixel
        let time = context.time
        let period = { (rate: Double) in Self.period(at: time, rate: rate) }
        let origin = { (window: FilmWindow?) in GridOrigin(x: UInt32(window?.origin.x ?? 0), y: UInt32(window?.origin.y ?? 0)) }
        let format = { (width: CGFloat, window: FilmWindow?, stage: FilmStage) in FilmFormat(pixel: Float(width) * 1000 / (window.map { Float($0.extent.x) } ?? Float(size.width) / pixel), stage: stage) }
        let square: (Float) -> CGSize = { side in CGSize(width: CGFloat(side), height: CGFloat(side)) }
        switch self {
        case .grain(let stock, let amount, let filmWidth, let chromatic, let seed, let rate, let window):
            let strength = Float(max(0, amount))
            let record = PictureGrain(
                scan: .init(),
                grain: FilmGrain(
                    format: format(filmWidth, window, .camera), origin: origin(window), seed: .init(seed: Int32(bitPattern: seed), period: period(rate), stream: PictureGrain.self),
                    amount: .init(x: strength, y: strength, z: strength)), stock: stock, chroma: Self.unit(chromatic))
            return EffectDraw(MediaFunction.grain, record)
        case .damage(let marks, let stock, let filmWidth, let pitch, let gateWeave, let flicker, let seed, let rate, let flickerRate, let weaveRate, let window):
            let format = format(filmWidth, window, .print)
            let frame = window.map { SIMD2<Float>($0.extent) } ?? SIMD2(Float(size.width), Float(size.height)) / pixel
            let still = { (stream: Any.Type) in SeedParameters(seed: Int32(bitPattern: seed), period: 0, stream: stream) }
            let damage = FilmDamage(
                format: format, origin: origin(window), frame: frame * format.pixel, pitch: Float(pitch) * 1000, index: period(rate), defocus: 0.3, lamp: SIMD2(0.6, 0.4), fading: .init(),
                unevenness: 0, unevennessSize: 9000, seed: still(FilmDamage.self), populations: UInt32(marks.count))
            let motion = max(0, gateWeave) * CGFloat(shortSide)
            let turn = time * max(0, weaveRate)
            let offset = Float(motion) * SIMD2(Float(sin(turn + Double(seed))), Float(sin(turn * 0.73 - Double(seed))) / 2)
            let flutter = FlickerGain(
                depth: Float(max(0, flicker)), position: Float(time * max(0, flickerRate)), octaves: NoiseOctaves(detail: 1, roughness: 0.5, lacunarity: 2), seed: still(FlickerGain.self))
            let record = FilmDamageRecord(picture: PictureDamage(damage: damage, stock: stock), flutter: flutter, weave: offset)
            let seeded = marks.enumerated().map { index, mark in
                var held = mark
                held.seed = SeedParameters(seed: mark.seed.seed ^ Int32(bitPattern: seed), period: UInt32(index), stream: FilmMarks.self)
                return held
            }
            return EffectDraw(MediaFunction.damage, record, payload: Data(elements: seeded), reach: square(Float(motion)))
        case .crtRaster(let curvature, let scanlineStrength, let maskStrength, let scanlineCount, let triads, let fade, let sweepRate, let miss, let interlaced, let phosphorGap):
            let width = Float(size.width) / pixel
            let height = Float(size.height) / pixel
            let pitch = max(4, triads.map { width / Float(max(1, $0)) } ?? pixels * 8 / 1080)
            let lines = UInt32(min(max(1, scanlineCount), max(1, CGFloat(height) / 2)))
            var tube = DisplayTube.pvm20m4u
            var view = DisplayView.front
            let face = SIMD2(tube.screen.face.size.y * width / height, tube.screen.face.size.y)
            let spacing = face.y / Float(lines)
            tube.screen.face.size = face
            tube.screen.face.bezel = 0
            tube.screen.face.curvature = SIMD2(repeating: 2 * Float(min(max(curvature, 0), 0.5)) / face.x)
            tube.screen.pitch = pitch * face.x / width
            tube.screen.leak = 1 - Self.unit(maskStrength)
            tube.screen.layout.apertures.0.halfExtent.y = 0.5 * (1 - Self.unit(phosphorGap))
            tube.lines = lines
            tube.fields = interlaced ? 2 : 1
            tube.spot = (3 - 2 * Self.unit(scanlineStrength)) * spacing * SIMD2(0.5, 1)
            tube.red = SIMD2((miss.x - miss.y) * tube.screen.pitch / 3, 0)
            tube.blue = SIMD2((miss.z - miss.y) * tube.screen.pitch / 3, 0)
            tube.misconvergence = 0
            view.photosite = 1
            if fade > 0, sweepRate > 0 {
                let refresh = Float(1 / sweepRate)
                tube.screen.rate = Float(sweepRate)
                tube.phosphor.decay = .init(repeating: refresh / (Float(fade) * Float(log(2.0))))
                view.opening = Float(time.truncatingRemainder(dividingBy: 1 / sweepRate))
                view.shutter = refresh / 8
            }
            return EffectDraw(MediaFunction.phosphor, UInt32.zero, payload: Data(elements: [TubeDisplayRecord(view: view, tube: tube)]), reach: CGSize(width: size.width * CGFloat(curvature), height: size.height * CGFloat(curvature)))
        case .vhsStatic(let tracking, let chromaBleed, let snowAmount, let seed, let rate, let snowDensity, let snowLength, let noise, _, let headSwitch, let lineCount):
            var path = VideoPath.vhs
            path.wiring = .separate
            path.frame = period(rate)
            path.seed = seed
            let blanked = path.standard.raster.lines - path.standard.raster.active
            path.standard.raster.active = UInt32(min(max(2, lineCount), 16_384))
            path.standard.raster.lines = path.standard.raster.active + blanked
            let perPoint = path.standard.raster.picture / Float(max(1, size.width))
            path.tape.transport.jitter = Float(max(0, tracking)) * perPoint
            path.tape.band.chroma = SIMD2(repeating: 1 / max(4 * Float(max(0, chromaBleed)) * shortSide / 1080 * perPoint, 1 / path.tape.band.luma))
            path.tape.compensation = 1 - Self.unit(snowAmount)
            path.tape.dropoutLength = Float(max(0, snowLength)) * shortSide * perPoint
            let grain = Float(max(0, noise))
            let luma = path.tape.band.luma
            let channel = 1.4 * path.tape.deviation + 2 * luma
            path.tape.carrierNoise = grain * (1 + path.tape.emphasis) * path.tape.deviation / luma * (3 * channel / luma).squareRoot()
            path.tape.chromaNoise = 0.35 * grain
            path.tape.transport.headLines = Self.unit(headSwitch) * Float(path.standard.raster.active / path.standard.raster.fields)
            var dropouts = snowDensity.record(at: time)
            dropouts.value /= max(path.tape.dropoutLength, perPoint)
            return EffectDraw(
                MediaFunction.tape, TapeStaticRecord(dropouts: dropouts, path: path), images: [snowDensity.follows?.picture?.image],
                reach: CGSize(width: CGFloat((path.tape.transport.headStep + 4 * path.tape.transport.jitter) / perPoint), height: 0))
        case .blockGlitch(let blockSize, let displacement, let density, let seed, let rate, let aspect, let split, let corruption, let stops, let levels):
            let cell = Double(max(1 / pixels, Float(blockSize) / 1080))
            let scatter = Scatter(spacing: cell, size: Varying(cell / 2), density: density, evenness: 0.75, levels: levels, growth: 1, seed: seed)
            var blocks = scatter.record(at: time, stream: BlockGlitchRecord.self)
            blocks.elements.seed.period = period(rate)
            let record = BlockGlitchRecord(
                blocks: blocks, aspect: Float(max(aspect, 0.125)), displacement: Float(abs(displacement)) * shortSide / 1080 * scale, split: split, corruption: Self.unit(corruption),
                stops: Float(max(0, stops)))
            let reach = record.displacement * max(1, abs(split.x), abs(split.y))
            return EffectDraw(MediaFunction.glitch, record, images: scatter.pictures, reach: CGSize(width: CGFloat(reach), height: 0))
        case .jpegDegrade(let quality, let color, let generations) where generations > 0:
            let unit = color.minimumCodedUnit &- 1
            let reach = CGSize(width: CGFloat(unit.x) * CGFloat(pixel), height: CGFloat(unit.y) * CGFloat(pixel))
            let record = JPEGParameters(quality: Self.percent(quality), color: color)
            return EffectDraw(MediaFunction.jpeg, record, reach: reach)
        case .jpegDegrade: return .unchanged
        case .dither(let levels, let spread, let mode, let seed, let rate, let thresholds):
            return EffectDraw(
                thresholds == nil ? mode.function : MediaFunction.mask,
                DitherRecord(levels: Float(max(2, levels)), spread: Float(min(max(spread, 0), 2)), seed: seed, frame: rate > 0 ? period(rate) : 0, doublings: mode.doublings), images: [thresholds])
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
                inkLimit: Float(min(max(1, limit), 4)), inkGamma: gamma.isFinite && gamma > 0 ? gamma : 1, centerOffset: .zero, inks: .init(cyan: .init(x: 0.0015, y: 0.3535, z: 0.772), magenta: .init(x: 0.7977, y: 0.004, z: 0.2162), yellow: .init(x: 1, y: 0.8512, z: 0.0015)))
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

    private static func period(at time: Double, rate: Double) -> UInt32 {
        let duration = Double(UInt64(UInt32.max) + 1)
        let clock = floor(time * max(0, rate))
        let wrapped = clock.truncatingRemainder(dividingBy: duration)
        return wrapped.isFinite ? UInt32(wrapped < 0 ? duration + wrapped : wrapped) : 0
    }

    // --- [ENCODING]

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
            let encoded: DisplayEncoding = input.linear == .linearDisplayP3 ? .displayP3 : .srgb
            let sheets = try session.resources(of: JPEGParameters.self, for: (source.width, source.height), in: graph) { allocator throws(RenderingError) in
                try (0..<2).map { _ throws(RenderingError) in try allocator.texture(width: source.width, height: source.height, pixelFormat: .rgba32Float, label: "JPEG.Codes") }
            }
            let count = min(generations, Int(JPEGLimit.generations.rawValue))
            let codes = PixelEncoding(encoding: encoded, alpha: .premultiplied)
            let authored = PixelEncoding(space: context.destination)
            let settings = ImageFinish.jpeg(JPEGParameters(quality: Self.percent(quality), color: color))
            let passes = try (0..<count).map { index throws(RenderingError) in try settings.pass(from: sheets[index % 2], into: sheets[(index + 1) % 2]) }
            let prepare = try ImagePresentation.copy(source, into: sheets[0], color: .init(from: authored, to: codes))
            let finish = try ImagePresentation.copy(sheets[count % 2], into: destination, color: .init(from: codes, to: authored))
            try EffectLibrary.encode([prepare] + passes + [finish], into: &graph, label: "JPEG")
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
                seed: .init(seed: 0, period: 0, stream: GlyphTiles.self), alignment: .init())
            let effect = ImageMosaic.glyphs(atlas: atlas, glyphCount: atlas.width / atlas.height, cell: SIMD2(repeating: pitch), colors: colors, settings: settings, followEdges: Self.unit(follow))
            try EffectLibrary.encode(try effect.passes(from: source, into: destination), into: &graph, label: "Glyphs")
        case .grain, .damage, .crtRaster, .vhsStatic, .blockGlitch, .dither, .halftone, .mosaic:
            try draw(in: context.size(of: destination), context: context, budget: budget).encode(source: source, destination: destination, context: context, into: &graph, image: image)
        }
    }
}
