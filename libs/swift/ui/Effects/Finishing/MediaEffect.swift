internal import Color
public import CoreGraphics
internal import CoreText
internal import EffectsLayout
internal import Imaging
public import ImagingLayout
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
@unsafe @preconcurrency internal import MetalKit
public import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

internal enum MediaFunction: String, EffectFunction {
    case phosphor
    case glitch
    case dither
    case mosaic
    case glyphs = "glyph_mosaic"

    var textureName: String? { self == .dither ? "image_dither" : nil }

    var usage: Shader.UsageType {
        switch self {
        case .dither: .colorEffect
        case .phosphor, .glitch, .mosaic, .glyphs: .layerEffect
        }
    }
}

public enum MediaEffect: Sendable {
    public enum DitherMode: Equatable, Sendable {
        case bayer(doublings: UInt32 = 2)
        case blueNoise
        case whiteNoise
    }

    // --- [SIGNALS]

    @MemberwiseInit(.public) public struct CRTRaster: RenderedEffect {
        public var tube: Display_tube = .pvm20m4u
        public var view: Display_view? = nil
        public var fieldRate: Float = 60_000 / 1001

        public var drivers: EffectDriver { fieldRate > 0 ? .clock : [] }

        public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs.tube, rhs.tube) && identical(lhs.seen, rhs.seen) && lhs.fieldRate == rhs.fieldRate }

        private var seen: Display_view { view ?? ImageDisplay.tube(tube).view }

        private func seen(at time: Double) -> Display_view { fieldRate > 0 ? seen.advanced(by: time, rate: fieldRate) : seen }

        public func draw(in frame: EffectFrame) -> EffectDraw {
            var fitted = tube
            fitted.screen.face.size.x = fitted.screen.face.size.y * Float(frame.bounds.size.width / max(frame.bounds.size.height, .leastNormalMagnitude))
            return EffectDraw(MediaFunction.phosphor, UInt32.zero, payload: Data(elements: [shader_tube_display(view: seen(at: frame.context.time), tube: fitted)]), reach: frame.bounds.size)
        }

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            let display = ImageDisplay.tube(tube).fitted(to: source)
            let view = seen(at: frame.context.time)
            try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
                input, output, _ throws(RenderingError) in try display.passes(from: input, into: output, view: view)
            }
        }
    }

    @MemberwiseInit(.public) public struct VHSStatic: ComputeEffect, Equatable {
        public var path: Video_path = .vhs

        public var drivers: EffectDriver { .clock }

        public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs.path, rhs.path) }

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            var shown = path
            shown.seconds = frame.context.time
            try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
                [shown] input, output, _ throws(RenderingError) in try shown.passes(from: input, into: output)
            }
        }
    }

    @MemberwiseInit(.public) public struct BlockGlitch: RenderedEffect {
        @MemberwiseInit(.public) public struct Tearing: Equatable, Sendable {
            public var band: Float = 0
            public var tear: Float = 0
            public var drift: Float = 0
            public var share: Float = 0
            public var ragged: Float = 0
            public var strip: Float = 0
            public var evenness: Float = 0
            public var joint: Float = 0
        }

        @MemberwiseInit(.public) public struct Stripes: Equatable, Sendable {
            public var wraps: Float = 0
            public var fall: Float = 0
            public var grain: Float = 0
        }

        public var blockSize: CGFloat = 37.8
        public var displacement: SIMD2<Float> = SIMD2(21.6, 0)
        public var density: Varying = Varying(0.18, follows: .clusters(), least: 0.2)
        public var seed: UInt32 = 0
        public var rate: Double = 12
        public var aspect: CGFloat = 1
        public var split: SIMD2<Float> = SIMD2(repeating: 1)
        public var corruption: CGFloat = 0
        public var stops: CGFloat = 4
        public var levels: Int = 3
        public var freeze: SIMD2<Float> = .zero
        public var fringe: SIMD2<Float> = .zero
        public var tearing: Tearing = .init()
        public var heading: Angle = .zero
        public var snap: Float = 0
        public var jitter: CGFloat = 0
        public var smear: CGFloat = 0
        public var wrap: metal_wrap_mode_code = .clamp
        public var layout: imaging_glitch_layout = .scattered
        public var divided: CGFloat = 0.5
        public var stripes: Stripes = .init()

        public var drivers: EffectDriver { rate > 0 ? .clock : [] }
        public var withoutFlashes: Self { with { glitch in glitch.rate = 0 } }

        private func scatter(cell: Double) -> Scatter { Scatter(spacing: cell, size: Varying(cell / 2), density: density, evenness: 0.75, levels: levels, growth: 1, seed: seed) }

        private func record(shortSide: Float, at context: EffectContext) -> (glitch: Glitch, blocks: shader_scatter) {
            let drawn: Float = 1 / 1080
            var blocks = scatter(cell: Double(max(1 / shortSide, Float(blockSize) * drawn))).record(at: context.time, stream: Glitch.self)
            blocks.elements.seed.draw = context.period(rate)
            var glitch = Glitch()
            (glitch.blocks, glitch.layout, glitch.divided) = (blocks.elements, layout, unit(divided))
            (glitch.shift, glitch.freeze, glitch.aspect, glitch.snap) = (displacement * drawn, freeze, Float(max(aspect, 0.125)), max(0, snap) * drawn)
            (glitch.split, glitch.lean, glitch.jitter, glitch.smear) = (fringe * drawn, .init(x: 1, y: 0, z: -1), unit(jitter), unit(smear))
            glitch.follow = .init(x: split.x, y: 1, z: split.y)
            (glitch.heading, glitch.band, glitch.tear, glitch.drift) = (heading.direction, max(0, tearing.band) * drawn, tearing.tear * drawn, tearing.drift * drawn)
            (glitch.torn, glitch.ragged, glitch.strip) = (min(max(tearing.share, 0), 1), tearing.ragged * drawn, max(0, tearing.strip) * drawn)
            (glitch.evenness, glitch.joint) = (min(max(tearing.evenness, 0), 1), max(0, tearing.joint) * drawn)
            (glitch.light, glitch.luma, glitch.chroma, glitch.stops) = (.init(rgb: .init(Gamut.sRGB.luminanceWeights)), unit(corruption), unit(corruption), Float(min(max(0, stops), 16)))
            (glitch.wraps, glitch.fall, glitch.grain) = (min(max(stripes.wraps, 0), 64), min(max(stripes.fall, 0), 1), min(max(stripes.grain, 0), 1))
            glitch.wrap = wrap
            return (glitch, blocks)
        }

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let shortSide = Float(frame.bounds.size.shortSide)
            let (glitch, blocks) = record(shortSide: shortSide / Float(frame.context.pixelLength), at: frame.context)
            let slide = abs(glitch.tear) + abs(glitch.drift) + abs(glitch.ragged) + simd_length(SIMD2(glitch.split.x, glitch.split.y))
            let moved = shortSide * (simd_abs(SIMD2(glitch.shift.x, glitch.shift.y)) * max(1, abs(split.x), abs(split.y)) + slide)
            return EffectDraw(
                MediaFunction.glitch, glitch, payload: Data(elements: [blocks.density, blocks.size, blocks.gain, blocks.attractor]), images: scatter(cell: 1).pictures(in: frame.bounds.size),
                reach: CGSize(width: CGFloat(moved.x), height: CGFloat(moved.y)))
        }

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            try textures.destination.requireExtent(of: [source])
            let (glitch, blocks) = record(shortSide: Float(min(source.width, source.height)), at: frame.context)
            let maps = try GeneratedLayer.coverages(of: blocks, pictures: textures.picture, like: source, context: frame.context, session: textures.session, graph: &graph)
            let roles: [imaging_glitch_role] = [.density, .size, .gain, .attractor]
            let coverages = Dictionary(uniqueKeysWithValues: zip(roles, maps).compactMap { role, map in map.map { (role, $0) } })
            _ = try graph.encode(glitch.plan(of: source, coverages: coverages, into: textures.destination))
        }
    }

    @MemberwiseInit(.public) public struct JPEGDegrade: ComputeEffect, Equatable {
        public var quality: CGFloat = 0.75
        public var color: Jpeg_color_code = .yCbCr420
        public var generations: Int = 1
        public var codedSize: SIMD2<Int>? = nil

        private var percent: Int32 {
            let given: CGFloat = quality.isNaN ? 0.05 : quality
            let share: CGFloat = min(max(given, 0.01), 1)
            return Int32((share * 100).rounded())
        }

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            let authored = metal_pixel_encoding(space: frame.context.destination)
            switch generations {
            case ...0: try graph.encode(ImagePresentation.copy(source, into: textures.destination, color: .init(from: authored, to: authored)))
            default:
                try textures.destination.requireExtent(of: [source])
                let input = frame.context.destination.stored(in: source.pixelFormat).displayEncoding
                let output = frame.context.destination.stored(in: textures.destination.pixelFormat).displayEncoding
                let encoded = shading_color_encoding(primaries: input.primaries, transfer: .srgb)
                let stages = try textures.session.resources(of: Self.self, for: (source.width, source.height, input != encoded, output != encoded), in: graph) { allocator throws(RenderingError) in
                    try [input != encoded, output != encoded].map { needed throws(RenderingError) in
                        needed ? try allocator.texture(width: source.width, height: source.height, pixelFormat: .rgba32Float, label: "JPEG.Codes") : nil
                    }
                }
                let codes = metal_pixel_encoding(encoding: encoded, alpha: .premultiplied)
                let prepare = try stages[0].map { target throws(RenderingError) in try ImagePresentation.copy(source, into: target, color: .init(from: authored, to: codes)) } ?? []
                let finish = try stages[1].map { decoded throws(RenderingError) in try ImagePresentation.copy(decoded, into: textures.destination, color: .init(from: codes, to: authored)) } ?? []
                let passes = try Jpeg_parameters(quality: percent, color: color).passes(
                    from: stages[0] ?? source, into: stages[1] ?? textures.destination, generations: generations, codedSize: codedSize)
                try EffectLibrary.encode(prepare + passes + finish, into: &graph, label: "JPEG")
            }
        }
    }

    // --- [PRINT]

    @MemberwiseInit(.public) public struct Dither: DrawnEffect {
        public var levels: CGFloat = 6
        public var spread: CGFloat = 0.85
        public var mode: DitherMode = .blueNoise
        public var seed: UInt32 = 1
        public var rate: Double = 0
        public var thresholds: Image? = nil

        public var drivers: EffectDriver { rate > 0 ? .clock : [] }

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let period = rate > 0 ? seed &+ frame.context.period(rate) : seed
            let pattern: Dither_parameters =
                switch (thresholds, mode) {
                case (.some, _): .init(.threshold_code_picture, period: period)
                case (nil, .bayer(let doublings)): .init(.threshold_code_dispersed, period: period, doublings: min(doublings, 8))
                case (nil, .blueNoise): .init(.threshold_code_sequence, period: period)
                case (nil, .whiteNoise): .init(.threshold_code_white, period: period)
                }
            let record = Quantized(max_code: Float(max(2, levels)) - 1, amount: Float(min(max(spread, 0), 2)), evenness: 0, kept_hue: 0, curve: .linear, mixture: 0, dither: pattern)
            return EffectDraw(MediaFunction.dither, record, images: [thresholds])
        }
    }

    @MemberwiseInit(.public) public struct Halftone: ComputeEffect {
        public var print: ImagePrint
        public var corner: SIMD2<Float>? = nil

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            let step = ColorDrawing.Step(UInt32.zero) { _ in .halftone(print, corner: corner) }
            try ColorDrawing("halftone", in: .linear, steps: [step]).encode(source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph)
        }
    }

    // --- [MOSAICS]

    @MemberwiseInit(.public) public struct Mosaic: RenderedEffect {
        public var blockSize: CGFloat = 24
        public var bevel: CGFloat = 0
        public var groutWidth: CGFloat = 0
        public var grout: Color = .black
        public var light: Angle = .degrees(-45)

        public var authoredColors: Set<Color> { [grout] }

        private func record(shortSide: Float, pixel: Float) -> EffectsLayout.shader_mosaic {
            let share = shortSide / 1080
            return EffectsLayout.shader_mosaic(
                block: max(pixel, Float(blockSize) * share), finish: Mosaic_finish(grout: Float(max(0, groutWidth)) * share, bevel: Float(max(0, bevel)) * share, light: light.direction * 0.65))
        }

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let record = record(shortSide: frame.bounds.size.shortSide, pixel: Float(frame.context.pixelLength))
            return EffectDraw(MediaFunction.mosaic, record, colors: [frame.context.resolveRGBA(grout)], reach: frame.bounds.size.cellReach(record.block))
        }

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            let record = record(shortSide: Float(min(source.width, source.height)), pixel: 1)
            let joint = EffectContext.convertLinearDisplayP3(frame.context.resolveRGBA(grout), to: frame.context.destination.stored(in: source.pixelFormat).linear)
            let tiles = ImageMosaic.grid(cell: SIMD2(repeating: record.block), finish: record.finish, grout: joint)
            try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
                input, output, _ throws(RenderingError) in try tiles.passes(from: input, into: output)
            }
        }
    }

    @MemberwiseInit(.public) public struct ASCIIMosaic: RenderedEffect {
        public var cellSize: CGFloat = 1080 / 29
        public var foregroundTint: Color? = nil
        public var tintOpacity: CGFloat = 0.35
        public var background: Color? = .black.opacity(0.65)
        public var followEdges: CGFloat = 0

        public var authoredColors: Set<Color> { .stated(foregroundTint, background) }

        private func pitch(shortSide: Float, pixel: Float) -> Float { max(pixel, Float(cellSize) * shortSide / 1080) }

        private func colors(in context: EffectContext) -> [SIMD4<Float>] {
            [foregroundTint.map { tint in context.resolveColor(tint, fallback: \.accent, opacity: min(max(tintOpacity, 0), 1)) } ?? .one, background.map(context.resolveRGBA) ?? .zero]
        }

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let record = shader_glyph_mosaic(
                pitch: pitch(shortSide: frame.bounds.size.shortSide, pixel: Float(frame.context.pixelLength)), follow: unit(followEdges), tinted: foregroundTint == nil ? 0 : 1)
            let atlas = MediaEffect.glyphs.map { Image(decorative: $0, scale: 1) }
            return EffectDraw(MediaFunction.glyphs, record, colors: colors(in: frame.context), images: [atlas], reach: frame.bounds.size.cellReach(record.pitch, follow: record.follow))
        }

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            let glyphs: CGImage
            switch MediaEffect.glyphs {
            case let picture?: glyphs = picture
            case nil: throw .unmet(.requiredInput)
            }
            let atlas = try textures.session.resources(of: Self.self, for: (glyphs.width, glyphs.height), in: graph) { allocator throws(RenderingError) -> any MTLTexture in
                let texture = try RenderingError.bridging(as: RenderingError.renderFailed) {
                    try MTKTextureLoader(device: textures.session.device).newTexture(cgImage: glyphs, options: [.SRGB: false, .textureUsage: MTLTextureUsage.shaderRead.rawValue])
                }
                allocator.track(texture)
                return texture
            }
            let palette = try GeneratedLayer.table(colors(in: frame.context), in: frame.context, for: source.pixelFormat, on: atlas.device)
            let settings = Glyph_tiles(
                luminance: .init(frame.context.destination.gamut.luminanceWeights), coloring: foregroundTint == nil ? .glyph_coloring_code_input : .glyph_coloring_code_text, saturation: 0, jitter: 0,
                side: UInt32(atlas.height), seed: .init(seed: 0, draw: 0, stream: Glyph_tiles.self), alignment: .init())
            let effect = try ImageMosaic.glyphs(
                atlas: atlas, glyphCount: atlas.width / atlas.height, cell: SIMD2(repeating: pitch(shortSide: Float(min(source.width, source.height)), pixel: 1)), colors: palette, settings: settings,
                followEdges: unit(followEdges))
            try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
                input, output, _ throws(RenderingError) in try effect.passes(from: input, into: output)
            }
        }
    }

    fileprivate static let glyphs: CGImage? = {
        let side = 32
        let width = CGFloat(side)
        let space = CGColorSpaceCreateDeviceRGB()
        let format = CGBitmapInfo(alpha: .premultipliedLast, byteOrder: .order32Big)
        func sheet(_ count: Int) -> CGContext? { unsafe CGContext(data: nil, width: side * count, height: side, bitsPerComponent: UInt8.bitWidth, bytesPerRow: 0, space: space, bitmapInfo: format) }
        let font = CTFont(.userFixedPitch, size: width * 0.9)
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
    }()
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func unit(_ value: CGFloat) -> Float { Float(min(max(value, 0), 1)) }

extension CGSize {
    fileprivate var shortSide: Float { Float(max(1, min(width, height))) }

    fileprivate func cellReach(_ spacing: Float, follow: Float = 0) -> CGSize {
        let size = SIMD2(Float(width), Float(height))
        let cells = pointwiseMax((size / spacing).rounded(.toNearestOrEven), .one)
        let reach = size / cells * (follow > 0 ? 1.5 : 1)
        return CGSize(width: CGFloat(reach.x), height: CGFloat(reach.y))
    }
}

extension EffectContext {
    fileprivate func period(_ rate: Double) -> UInt32 {
        let duration = Double(UInt64(UInt32.max) + 1)
        let wrapped = floor(time * max(0, rate)).truncatingRemainder(dividingBy: duration)
        return wrapped.isFinite ? UInt32(wrapped < 0 ? duration + wrapped : wrapped) : 0
    }
}

extension SurfaceEffect where Self == MediaEffect.CRTRaster { public static var crtRaster: Self { Self() } }
extension SurfaceEffect where Self == MediaEffect.VHSStatic { public static var vhsStatic: Self { Self() } }
extension SurfaceEffect where Self == MediaEffect.BlockGlitch { public static var blockGlitch: Self { Self() } }
extension SurfaceEffect where Self == MediaEffect.Dither { public static var dither: Self { Self() } }
extension SurfaceEffect where Self == MediaEffect.Mosaic { public static var mosaic: Self { Self() } }
extension SurfaceEffect where Self == MediaEffect.ASCIIMosaic { public static var asciiMosaic: Self { Self() } }
