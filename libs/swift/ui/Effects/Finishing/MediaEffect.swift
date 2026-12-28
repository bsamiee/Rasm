internal import Color
public import CoreGraphics
internal import CoreText
internal import EffectsLayout
public import Imaging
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
    case grain = "film_grain"
    case damage = "film_damage"
    case phosphor
    case tape = "tape_static"
    case glitch
    case dither
    case mosaic
    case glyphs = "glyph_mosaic"

    var usage: Shader.UsageType {
        switch self {
        case .grain, .damage, .dither: .colorEffect
        case .phosphor, .tape, .glitch, .mosaic, .glyphs: .layerEffect
        }
    }
}

public enum MediaEffect: Sendable {
    public struct FilmWindow: Equatable, Sendable {
        public let extent: SIMD2<Int>
        public let origin: SIMD2<Int>

        public init(extent: SIMD2<Int>, origin: SIMD2<Int> = .zero) throws(RenderingError) {
            try RenderingError.require((0..<2).allSatisfy { extent[$0] > 0 && origin[$0] >= 0 && origin[$0] < extent[$0] }, .region)
            self.extent = extent
            self.origin = origin
        }

        fileprivate var first: metal_grid_origin { metal_grid_origin(x: UInt32(origin.x), y: UInt32(origin.y)) }
    }

    @MemberwiseInit(.public) public struct FilmGauge: Equatable, Sendable {
        public static let super35 = Self(frame: SIMD2(24_890, 18_660), pitch: 19_000)
        public static let super16 = Self(frame: SIMD2(12_520, 7_410), pitch: 7_620)
        public static let still35 = Self(frame: SIMD2(36_000, 24_000), pitch: 38_000)

        public var frame: SIMD2<Float>
        public var pitch: Float

        fileprivate func pixel(across width: Int) -> Float { max(frame.x, 1) / Float(max(1, width)) }
    }

    public enum DitherMode: Equatable, Sendable {
        case bayer(doublings: UInt32 = 2)
        case blueNoise
        case whiteNoise
    }

    // --- [FILM]

    @MemberwiseInit(.public) public struct Grain: DrawnEffect {
        public var stock: film_stock_code = .vision3Tungsten500
        public var amount: SIMD3<Float> = SIMD3(repeating: 1.3)
        public var chromatic: CGFloat = 1
        public var gauge: FilmGauge = .super35
        public var seed: UInt32 = 0
        public var rate: Double = 24
        public var window: FilmWindow? = nil

        public var drivers: EffectDriver { rate > 0 ? .clock : [] }

        private func record(width: Int, at context: EffectContext) -> Picture_grain {
            Picture_grain(
                stock == .measured ? .none : stock, pixelMicrometers: gauge.pixel(across: window?.extent.x ?? width), amount: simd_max(amount, .zero), chroma: unit(chromatic),
                origin: window?.first ?? .init(), seed: seed, frame: context.period(rate))
        }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            EffectDraw(MediaFunction.grain, record(width: Int((size.width / context.pixelLength).rounded()), at: context))
        }

        public func encode(
            source: any MTLTexture, image _: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            let record = record(width: source.width, at: context)
            let step = ColorDrawing.Step(record) { _ throws(RenderingError) in try .grain(record) }
            try ColorDrawing(MediaFunction.grain.name, in: .linear, steps: [step]).encode(source: source, destination: destination, context: context, session: session, into: &graph)
        }
    }

    @MemberwiseInit(.public) public struct Damage: DrawnEffect {
        public static let worn = [film_marks_dust, film_marks_lint, film_marks_scratches, film_marks_chips]

        public var marks: [Film_marks] = Self.worn
        public var amount: Float = 1
        public var stock: film_stock_code = .vision_2383
        public var gauge: FilmGauge = .super35
        public var rate: Double = 18
        public var defocus: Float = 0
        public var lamp: SIMD2<Float> = .zero
        public var fading: SIMD3<Float> = .zero
        public var unevenness: Float = 0
        public var unevennessSize: Float = 5_000
        public var seed: UInt32 = 0
        public var window: FilmWindow? = nil

        public var drivers: EffectDriver { rate > 0 && !marks.isEmpty ? .clock : [] }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            Data(elements: lhs.populations) == Data(elements: rhs.populations) && (lhs.stock, lhs.gauge, lhs.rate, lhs.defocus) == (rhs.stock, rhs.gauge, rhs.rate, rhs.defocus)
                && (lhs.lamp, lhs.fading, lhs.unevenness, lhs.unevennessSize, lhs.seed) == (rhs.lamp, rhs.fading, rhs.unevenness, rhs.unevennessSize, rhs.seed) && lhs.window == rhs.window
        }

        private var populations: [Film_marks] {
            marks.prefix(Int(Film_damage_limit.film_damage_limit_populations.rawValue)).map { mark in
                var held = mark
                held.density *= max(0, amount)
                held.seed = metal_seed_parameters(seed: mark.seed.seed ^ Int32(bitPattern: seed), period: mark.seed.period, stream: Film_marks.self)
                return held
            }
        }

        private func record(width: Int, at context: EffectContext) -> Picture_damage {
            var record = Picture_damage(
                stock == .measured ? .none : stock, pixelMicrometers: gauge.pixel(across: window?.extent.x ?? width), frameMicrometers: gauge.frame, pitchMicrometers: gauge.pitch,
                index: context.period(rate), origin: window?.first ?? .init(), defocus: min(max(defocus, 0), 1), lamp: lamp, fading: simd_clamp(fading, .zero, .one),
                unevenness: (min(max(unevenness, 0), 1), max(unevennessSize, 100)), seed: seed)
            record.damage.populations = UInt32(populations.count)
            return record
        }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            EffectDraw(MediaFunction.damage, record(width: Int((size.width / context.pixelLength).rounded()), at: context), payload: Data(elements: populations))
        }

        public func encode(
            source: any MTLTexture, image _: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            let (record, populations) = (record(width: source.width, at: context), populations)
            let step = ColorDrawing.Step(record) { _ throws(RenderingError) in try .damage(record, marks: populations) }
            try ColorDrawing(MediaFunction.damage.name, in: .linear, steps: [step]).encode(source: source, destination: destination, context: context, session: session, into: &graph)
        }
    }

    @MemberwiseInit(.public) public struct GateWeave: CoordinateWarp {
        public var amount: CGFloat = 0.0006
        public var rate: Double = 3
        public var seed: UInt32 = 0

        public var drivers: EffectDriver { rate > 0 && amount > 0 ? .clock : [] }

        public func warp(in size: CGSize, pointLength _: CGFloat, context: EffectContext) -> WarpDrawing? {
            let turn = context.time * max(0, rate)
            let share = Float(max(0, amount)) * size.extent.min() / simd_max(size.extent, .one)
            let offset = share * SIMD2(Float(sin(turn + Double(seed))), Float(sin(turn * 0.73 - Double(seed))) / 2)
            return WarpDrawing(offset: offset, extent: size.extent)
        }
    }

    @MemberwiseInit(.public) public struct Flicker: ColorEffect {
        public var stops: Float = 0.04
        public var rate: Double = 12
        public var seed: UInt32 = 0

        public var drivers: EffectDriver { rate > 0 && stops > 0 ? .clock : [] }
        public var withoutFlashes: Self { with { lamp in lamp.stops = 0 } }

        public func drawing(in _: CGSize, context: EffectContext) -> ColorDrawing {
            let turn = context.time * max(0, rate)
            let sway = [1.0, 0.618, 2.414].enumerated().reduce(0) { sum, wave in sum + sin(turn * wave.element + Double(seed &+ UInt32(wave.offset))) } / 3
            let gain = exp2(max(0, stops) * Float(sway))
            return stops > 0 ? ColorDrawing(Affine_parameters.function, in: .linear, steps: [.init(Affine_parameters(simd_float3x3(diagonal: SIMD3(repeating: gain))))]) : .unchanged
        }
    }

    // --- [SIGNALS]

    @MemberwiseInit(.public) public struct CRTRaster: DrawnEffect {
        public var tube: Display_tube = .pvm20m4u
        public var view: Display_view? = nil
        public var fieldRate: Float = 60_000 / 1001

        public var drivers: EffectDriver { fieldRate > 0 ? .clock : [] }

        public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs.tube, rhs.tube) && identical(lhs.seen, rhs.seen) && lhs.fieldRate == rhs.fieldRate }

        private var seen: Display_view { view ?? ImageDisplay.tube(tube).view }

        private func seen(at time: Double) -> Display_view { fieldRate > 0 ? seen.advanced(by: time, rate: fieldRate) : seen }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            var fitted = tube
            fitted.screen.face.size.x = fitted.screen.face.size.y * Float(size.width / max(size.height, .leastNormalMagnitude))
            return EffectDraw(MediaFunction.phosphor, UInt32.zero, payload: Data(elements: [shader_tube_display(view: seen(at: context.time), tube: fitted)]), reach: size)
        }

        public func encode(
            source: any MTLTexture, image _: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            let display = ImageDisplay.tube(tube).fitted(to: source)
            let view = seen(at: context.time)
            try EffectLibrary.filter(Self.self, source: source, destination: destination, context: context, session: session, into: &graph) { input, output, _ throws(RenderingError) in
                try display.passes(from: input, into: output, view: view)
            }
        }
    }

    @MemberwiseInit(.public) public struct VHSStatic: DrawnEffect {
        public var path: Video_path = .vhs
        public var generations: Int = 1
        public var dropouts: Varying? = nil

        public var drivers: EffectDriver { EffectDriver.clock.union(losses.modulation?.drivers ?? []) }

        public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs.path, rhs.path) && (lhs.generations, lhs.dropouts) == (rhs.generations, rhs.dropouts) }

        private var copies: Int { path.tape.deviation > 0 ? min(max(0, generations), Video_path.generationLimit) : 0 }
        private var losses: Varying { copies == 0 ? 0 : dropouts ?? Varying(Double(path.tape.dropouts)) }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let shown = path.advanced(by: context.time)
            let record = shader_tape_static(dropouts: losses.record(at: context.time), path: shown)
            return EffectDraw(MediaFunction.tape, record, payload: Data(elements: [UInt32(copies)]), images: [losses.modulation?.picture(in: size)?.image], reach: size)
        }

        public func encode(
            source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            let lost = losses.record(at: context.time, textured: image != nil)
            var shown = path.advanced(by: context.time)
            shown.tape.dropouts = lost.value
            let coverage = try lost.mask(over: source, image: image, context: context, session: session, into: &graph).map { (texture: $0, least: lost.least) }
            try EffectLibrary.filter(Self.self, source: source, destination: destination, context: context, session: session, into: &graph) { [shown] input, output, _ throws(RenderingError) in
                try shown.passes(from: input, into: output, generations: copies, dropoutCoverage: coverage)
            }
        }
    }

    @MemberwiseInit(.public) public struct BlockGlitch: DrawnEffect {
        @MemberwiseInit(.public) public struct Tearing: Equatable, Sendable {
            public var band: Float = 0
            public var tear: Float = 0
            public var drift: Float = 0
            public var share: Float = 0
            public var ragged: Float = 0
            public var strip: Float = 0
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

        public var drivers: EffectDriver { rate > 0 ? .clock : [] }
        public var withoutFlashes: Self { with { glitch in glitch.rate = 0 } }

        private func scatter(cell: Double) -> Scatter { Scatter(spacing: cell, size: Varying(cell / 2), density: density, evenness: 0.75, levels: levels, growth: 1, seed: seed) }

        private func record(shortSide: Float, at context: EffectContext) -> (glitch: Glitch, blocks: shader_scatter) {
            let scale = shortSide / 1080
            var blocks = scatter(cell: Double(max(1 / shortSide, Float(blockSize) / 1080))).record(at: context.time, stream: Glitch.self)
            blocks.elements.seed.period = context.period(rate)
            let luma = Gamut.sRGB.luminanceWeights
            let glitch = Glitch(
                blocks: blocks.elements, shift: displacement * scale, freeze: freeze, heading: heading.direction, split: fringe * scale, lean: .init(x: 1, y: 0, z: -1),
                follow: .init(x: split.x, y: 1, z: split.y), weights: SIMD2(luma.x, luma.z), aspect: Float(max(aspect, 0.125)), snap: max(0, snap) * scale, band: max(0, tearing.band) * scale,
                tear: tearing.tear * scale, drift: tearing.drift * scale, torn: min(max(tearing.share, 0), 1), ragged: tearing.ragged * scale, strip: max(0, tearing.strip) * scale,
                jitter: unit(jitter), smear: unit(smear), luma: unit(corruption), chroma: unit(corruption), stops: Float(min(max(0, stops), 16)), wrap: wrap)
            return (glitch, blocks)
        }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let pixel = Float(context.pixelLength)
            let (glitch, blocks) = record(shortSide: size.shortSide / pixel, at: context)
            let slide = abs(glitch.tear) + abs(glitch.drift) + abs(glitch.ragged) + simd_length(fringe) * size.shortSide / 1080 / pixel
            let moved = simd_abs(SIMD2(glitch.shift.x, glitch.shift.y)) * max(1, abs(split.x), abs(split.y)) + slide
            return EffectDraw(
                MediaFunction.glitch, glitch, payload: Data(elements: [blocks.density, blocks.size, blocks.gain, blocks.attractor]), images: scatter(cell: 1).pictures(in: size),
                reach: CGSize(width: CGFloat(moved.x * pixel), height: CGFloat(moved.y * pixel)))
        }

        public func encode(
            source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            try destination.requireExtent(of: [source])
            let (glitch, blocks) = record(shortSide: Float(min(source.width, source.height)), at: context)
            let maps = try GeneratedLayer.coverages(of: blocks, pictures: image, like: source, context: context, session: session, graph: &graph)
            let handles: [(WritableKeyPath<Glitch, metal_table_texture>, (any MTLTexture)?)] = [
                (\.blocks.density.coverage, maps[0]), (\.blocks.size.coverage, maps[1]), (\.blocks.gain.coverage, maps[2]), (\.blocks.attractor.coverage, maps[3])
            ]
            try EffectLibrary.encode(glitch.passes(from: source, attaching: handles, into: destination), into: &graph, label: "Effects.Glitch")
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

        public func encode(
            source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            let authored = metal_pixel_encoding(space: context.destination)
            switch generations {
            case ...0: try graph.encode(ImagePresentation.copy(source, into: destination, color: .init(from: authored, to: authored)))
            default:
                try destination.requireExtent(of: [source])
                let input = context.destination.stored(in: source.pixelFormat).displayEncoding
                let output = context.destination.stored(in: destination.pixelFormat).displayEncoding
                let encoded: metal_display_encoding = input.linear == .linear_display_p3 ? .display_p3 : .srgb
                let stages = try session.resources(of: Self.self, for: (source.width, source.height, input != encoded, output != encoded), in: graph) { allocator throws(RenderingError) in
                    try [input != encoded, output != encoded].map { needed throws(RenderingError) in
                        needed ? try allocator.texture(width: source.width, height: source.height, pixelFormat: .rgba32Float, label: "JPEG.Codes") : nil
                    }
                }
                let codes = metal_pixel_encoding(encoding: encoded, alpha: .premultiplied)
                let prepare = try stages[0].map { target throws(RenderingError) in try ImagePresentation.copy(source, into: target, color: .init(from: authored, to: codes)) } ?? []
                let finish = try stages[1].map { decoded throws(RenderingError) in try ImagePresentation.copy(decoded, into: destination, color: .init(from: codes, to: authored)) } ?? []
                let passes = try Jpeg_parameters(quality: percent, color: color).passes(from: stages[0] ?? source, into: stages[1] ?? destination, generations: generations, codedSize: codedSize)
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

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let (threshold, doublings): (shader_threshold, UInt32) =
                switch (thresholds, mode) {
                case (.some, _): (.mask, 0)
                case (nil, .bayer(let doublings)): (.dispersed, min(doublings, 8))
                case (nil, .blueNoise): (.blue, 0)
                case (nil, .whiteNoise): (.white, 0)
                }
            let record = EffectsLayout.shader_dither(
                threshold: threshold, levels: Float(max(2, levels)), spread: Float(min(max(spread, 0), 2)), seed: seed, frame: rate > 0 ? context.period(rate) : 0, doublings: doublings)
            return EffectDraw(MediaFunction.dither, record, images: [thresholds])
        }

        public func encode(
            source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            try RenderingError.require(thresholds == nil || image != nil, .requiredInput)
            let period = rate > 0 ? seed &+ context.period(rate) : seed
            let pattern: Dither_parameters =
                switch (image, mode) {
                case (.some, _): .init(.threshold_code_screen, period: period)
                case (nil, .bayer(let doublings)): .init(.threshold_code_dispersed, period: period, doublings: min(doublings, 8))
                case (nil, .blueNoise): .init(.threshold_code_sequence, period: period)
                case (nil, .whiteNoise): .init(.threshold_code_white, period: period)
                }
            let record = Quantized(max_code: Float(max(2, levels)) - 1, amount: Float(min(max(spread, 0), 2)), evenness: 0, kept_hue: 0, curve: .linear, mixture: 0, dither: pattern)
            let step = ColorDrawing.Step(record) { _ throws(RenderingError) in try .quantized(record, thresholds: image) }
            try ColorDrawing(MediaFunction.dither.name, in: .signal, steps: [step]).encode(source: source, destination: destination, context: context, session: session, into: &graph)
        }
    }

    @MemberwiseInit(.public) public struct Halftone: ComputeEffect {
        public var print: ImagePrint
        public var corner: SIMD2<Float>? = nil

        public func encode(
            source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            let step = ColorDrawing.Step(UInt32.zero) { _ in .halftone(print, corner: corner) }
            try ColorDrawing("halftone", in: .linear, steps: [step]).encode(source: source, destination: destination, context: context, session: session, into: &graph)
        }
    }

    // --- [MOSAICS]

    @MemberwiseInit(.public) public struct Mosaic: DrawnEffect {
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

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let record = record(shortSide: size.shortSide, pixel: Float(context.pixelLength))
            return EffectDraw(MediaFunction.mosaic, record, colors: [context.resolveRGBA(grout)], reach: size.cellReach(record.block))
        }

        public func encode(
            source: any MTLTexture, image _: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            let record = record(shortSide: Float(min(source.width, source.height)), pixel: 1)
            let joint = EffectContext.convertLinearDisplayP3(context.resolveRGBA(grout), to: context.destination.stored(in: source.pixelFormat).linear)
            let tiles = ImageMosaic.grid(cell: SIMD2(repeating: record.block), finish: record.finish, grout: joint)
            try EffectLibrary.filter(Self.self, source: source, destination: destination, context: context, session: session, into: &graph) { input, output, _ throws(RenderingError) in
                try tiles.passes(from: input, into: output)
            }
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
            [foregroundTint.map { tint in context.resolveColor(tint, fallback: \.accent, opacity: min(max(tintOpacity, 0), 1)) } ?? .one, background.map(context.resolveRGBA) ?? .zero]
        }

        public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let record = shader_glyph_mosaic(pitch: pitch(shortSide: size.shortSide, pixel: Float(context.pixelLength)), follow: unit(followEdges), tinted: foregroundTint == nil ? 0 : 1)
            let atlas = MediaEffect.glyphs.map { Image(decorative: $0, scale: 1) }
            return EffectDraw(MediaFunction.glyphs, record, colors: colors(in: context), images: [atlas], reach: size.cellReach(record.pitch, follow: record.follow))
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
            let palette = try GeneratedLayer.table(colors(in: context), in: context, for: source.pixelFormat, on: atlas.device)
            let settings = Glyph_tiles(
                luminance: .init(context.destination.gamut.luminanceWeights), coloring: foregroundTint == nil ? .glyph_coloring_code_input : .glyph_coloring_code_text, saturation: 0, jitter: 0,
                side: UInt32(atlas.height), seed: .init(seed: 0, period: 0, stream: Glyph_tiles.self), alignment: .init())
            let effect = try ImageMosaic.glyphs(
                atlas: atlas, glyphCount: atlas.width / atlas.height, cell: SIMD2(repeating: pitch(shortSide: Float(min(source.width, source.height)), pixel: 1)), colors: palette, settings: settings,
                followEdges: unit(followEdges))
            try EffectLibrary.filter(Self.self, source: source, destination: destination, context: context, session: session, into: &graph) { input, output, _ throws(RenderingError) in
                try effect.passes(from: input, into: output)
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

extension SurfaceEffect where Self == MediaEffect.Grain { public static var grain: Self { Self() } }
extension SurfaceEffect where Self == MediaEffect.Damage { public static var damage: Self { Self() } }
extension SurfaceEffect where Self == MediaEffect.CRTRaster { public static var crtRaster: Self { Self() } }
extension SurfaceEffect where Self == MediaEffect.VHSStatic { public static var vhsStatic: Self { Self() } }
extension SurfaceEffect where Self == MediaEffect.BlockGlitch { public static var blockGlitch: Self { Self() } }
extension SurfaceEffect where Self == MediaEffect.GateWeave { public static var gateWeave: Self { Self() } }
extension SurfaceEffect where Self == MediaEffect.Flicker { public static var flicker: Self { Self() } }
extension SurfaceEffect where Self == MediaEffect.Dither { public static var dither: Self { Self() } }
extension SurfaceEffect where Self == MediaEffect.Mosaic { public static var mosaic: Self { Self() } }
extension SurfaceEffect where Self == MediaEffect.ASCIIMosaic { public static var asciiMosaic: Self { Self() } }
