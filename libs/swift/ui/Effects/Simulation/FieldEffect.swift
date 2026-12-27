public import CoreGraphics
internal import Darwin
internal import EffectsLayout
public import ImagingLayout
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum ProceduralFunction: String, EffectFunction {
    case starfield
    case lightning
    case patternGrid = "pattern_grid"
    case shape
    case population = "population_field"
    case alphaOutline = "alpha_outline"

    var usage: Shader.UsageType {
        switch self {
        case .starfield, .population, .alphaOutline: .layerEffect
        case .lightning, .patternGrid, .shape: .colorEffect
        }
    }

    var dithersColor: Bool { self == .starfield }
}

// --- [CLOUDS]

@MemberwiseInit(.public) public struct NoiseField: ColorEffect {
    @MemberwiseInit(.public) public struct Bend: Equatable, Sendable {
        public var noise: WarpEffect.Noise = .init()
        public var reach: CGFloat = 0.05
    }

    @MemberwiseInit(.public) public struct Vortex: Equatable, Sendable {
        public var radius: CGFloat = 0.5
        public var twist: Angle = .degrees(180)
        public var tunnel: CGFloat = 0
        public var arms: Int = 2
        public var turnsPerSecond: Double = 0
    }

    @MemberwiseInit(.public) public struct Matter: Equatable, Sendable {
        public var extinction: SIMD3<Float>? = nil
        public var absorption: Float = 1
        public var light: SIMD2<Float> = SIMD2(-1, 1)
        public var shadow: Float = 0
        public var bank: Float = 0
    }

    public var noise: WarpEffect.Noise = .init()
    public var cell: CGSize = CGSize(width: 0.2, height: 0.2)
    public var opacity: CGFloat = 0.5
    public var colors: [Color] = [.clear, Color(.sRGBLinear, white: 0.5, opacity: 0.25), .white]
    public var glow: [Color] = []
    public var contrast: CGFloat = 1
    public var angle: Angle = .zero
    public var center: UnitPoint = .center
    public var envelope: CGSize = .zero
    public var bend: Bend? = nil
    public var vortex: Vortex? = nil
    public var matter: Matter = .init()
    public var seed: UInt32 = 0

    public var drivers: EffectDriver {
        let moves = [noise, bend?.noise].compactMap(\.self).contains { noise in noise.drift != .zero || noise.evolution != 0 }
        return moves || (vortex?.turnsPerSecond ?? 0) != 0 ? .clock : []
    }
    public var authoredColors: Set<Color> { Set(colors + glow) }

    public func drawing(in size: CGSize, context: EffectContext) -> ColorDrawing {
        let palette = colors.isEmpty ? [.zero, context.resolveLinearSRGB(.primary)] : colors.map(context.resolveLinearSRGB)
        let pixels = SIMD2(Float(size.width), Float(size.height)) / Float(context.pixelLength)
        let side = max(1, min(pixels.x, pixels.y))
        let (cosine, sine) = (Float(cos(angle.radians)) / side, Float(sin(angle.radians)) / side)
        let middle = SIMD2(Float(center.x), Float(center.y)) * pixels
        let frame = metal_packed_float3x2(rows: (SIMD2(cosine, -sine), SIMD2(sine, cosine) * -1, SIMD2(-(cosine * middle.x) + sine * middle.y, sine * middle.x + cosine * middle.y)))
        let sway = bend?.noise.layout(cell: cell, rise: 0, evolution: 0, time: context.time) ?? .init()
        let light = matter.light == .zero ? .zero : simd_normalize(matter.light) * Float(min(cell.width, cell.height))
        let turns = context.time * (vortex?.turnsPerSecond ?? 0)
        let extinction = matter.extinction ?? SIMD3(repeating: -1)
        let record = ImagingLayout.Cloud_picture(
            colors: .init(), glow: .init(), cover: metal_varying_parameters(coverage: .init(), value: 1, least: 1), noise: noise.layout(cell: cell, rise: 0, evolution: 0, time: context.time),
            bend: sway, frame: frame, within: metal_packed_float3x2(rows: (SIMD2(side / pixels.x, 0), SIMD2(0, -side / pixels.y), SIMD2(Float(center.x), Float(center.y)))),
            seed: metal_seed_parameters(seed: Int32(bitPattern: seed), period: 0, stream: ImagingLayout.Cloud_picture.self), bend_reach: Float(bend?.reach ?? 0),
            vortex_radius: Float(max(vortex?.radius ?? 0, 0)), vortex_twist: Float((vortex?.twist.radians ?? 0) / (2 * .pi)), vortex_tunnel: Float(vortex?.tunnel ?? 0),
            vortex_turns: Float(turns - turns.rounded(.down)), vortex_arms: UInt32(min(max(vortex?.arms ?? 1, 1), 64)),
            envelope: SIMD2(envelope.width > 0 ? Float(1 / envelope.width) : 0, envelope.height > 0 ? Float(1 / envelope.height) : 0), contrast: Float(max(0, contrast)),
            extinction: .init(x: extinction.x, y: extinction.y, z: extinction.z), absorbed: min(max(matter.absorption, 0), 1), toward_light: light, shadow: matter.shadow, bank: max(0, matter.bank))
        let (ink, shine) = (ColorDrawing.Table([palette]), ColorDrawing.Table([glow.map(context.resolveLinearSRGB)]))
        let step = ColorDrawing.Step(record, tables: [ink, shine]) { [isLit = !glow.isEmpty] device throws(RenderingError) in
            .cloud(record, colors: try EffectLibrary.table(ink, on: device), glow: isLit ? try EffectLibrary.table(shine, on: device) : nil)
        }
        return ColorDrawing("cloud", in: .linear, share: Float(opacity.unit), steps: [step])
    }
}

@MemberwiseInit(.public) public struct ThemeBackdrop: ColorEffect {
    public var speed: CGFloat = 0.35
    public var accentStrength: CGFloat = 0.45
    public var center: UnitPoint = UnitPoint(x: 0.5, y: 0.35)
    public var spread: CGFloat = 0.9
    public var cloudSize: CGFloat = 0.43
    public var opacity: CGFloat = 0.65
    public var seed: UInt32 = 1

    public var drivers: EffectDriver { speed != 0 ? .clock : [] }

    public func drawing(in size: CGSize, context: EffectContext) -> ColorDrawing {
        let canvas = context.theme.canvas
        let glow = canvas + Float(accentStrength.unit) * (context.theme.accent - canvas)
        let noise = WarpEffect.Noise(octaves: .init(detail: 2, roughness: 0.5, lacunarity: 2), evolution: speed)
        return NoiseField(
            noise: noise, cell: CGSize(width: cloudSize, height: cloudSize), opacity: opacity, colors: [canvas, glow].map(EffectContext.color(inLinearDisplayP3:)), center: center,
            envelope: CGSize(width: spread, height: spread), seed: seed
        ).drawing(in: size, context: context)
    }
}

@MemberwiseInit(.public) public struct Mist: ColorEffect {
    public var density: CGFloat = 0.68
    public var cloudSize: CGFloat = 0.6 * 16 / 9
    public var speed: CGFloat = 0.12
    public var tint: Color = Color(.sRGBLinear, red: 0.88, green: 0.92, blue: 0.97)
    public var height: Float = 0.62
    public var octaves: Double = 5
    public var seed: UInt32 = 0

    public var drivers: EffectDriver { speed != 0 ? .clock : [] }
    public var authoredColors: Set<Color> { [tint] }

    public func drawing(in size: CGSize, context: EffectContext) -> ColorDrawing {
        let width = max(cloudSize, .leastNormalMagnitude)
        let noise = WarpEffect.Noise(octaves: .init(detail: Float(octaves - 1), roughness: 0.52, lacunarity: 2.05), distortion: 0.15, drift: CGSize(width: width / 24, height: 0), evolution: speed)
        return NoiseField(
            noise: noise, cell: CGSize(width: width, height: width * 19 / 60), opacity: density > 0 ? 1 : 0, colors: [tint.opacity(0), tint], contrast: 1.2, center: UnitPoint(x: 0.5, y: 1),
            bend: .init(noise: .init(evolution: speed), reach: 0.05), matter: .init(extinction: SIMD3(repeating: Float(max(density, 0))), shadow: 0.32, bank: max(0, height)), seed: seed
        ).drawing(in: size, context: context)
    }
}

// --- [PLASMA]

@MemberwiseInit(.public) public struct Plasma: ColorEffect {
    public var frequency: CGFloat = 6
    public var speed: CGFloat = 1.4
    public var intensity: CGFloat = 0.65
    public var depth: UInt32 = 3
    public var distortion: Float = 1
    public var primaryColor: Color? = nil
    public var secondaryColor: Color? = nil

    public var drivers: EffectDriver { speed != 0 ? .clock : [] }
    public var authoredColors: Set<Color> { .stated(primaryColor, secondaryColor) }

    public func drawing(in size: CGSize, context: EffectContext) -> ColorDrawing {
        let colors = [context.resolveColor(secondaryColor, fallback: \.selection), context.resolveColor(primaryColor, fallback: \.accent)].map(EffectContext.color(inLinearDisplayP3:))
        let cell = 1 / max(1, frequency)
        return NoiseField(
            noise: .init(basis: .magic(depth: min(max(depth, 1), 10)), distortion: distortion, evolution: speed), cell: CGSize(width: cell, height: cell), opacity: intensity, colors: colors,
            matter: .init(absorption: 0)
        ).drawing(in: size, context: context)
    }
}

@MemberwiseInit(.public) public struct PlasmaBands: ColorEffect {
    public var frequency: CGFloat = 5.5
    public var kind: metal_wave_type_code = .bands
    public var profile: metal_wave_profile_code = .sine
    public var distortion: CGFloat = 4.14
    public var angle: Angle = .degrees(45)
    public var phase: Float = 0
    public var drift: CGFloat = 0.4
    public var threshold: CGFloat = 0.521
    public var softness: CGFloat = 0.15
    public var opacity: CGFloat = 0.75
    public var primaryColor: Color? = nil
    public var secondaryColor: Color? = nil
    public var seed: UInt32 = 15

    public var drivers: EffectDriver { drift != 0 ? .clock : [] }
    public var authoredColors: Set<Color> { .stated(primaryColor, secondaryColor) }

    public func drawing(in size: CGSize, context: EffectContext) -> ColorDrawing {
        let colors = [context.resolveColor(secondaryColor, fallback: \.canvas), context.resolveColor(primaryColor, fallback: \.accent)].map(EffectContext.color(inLinearDisplayP3:))
        let cell = 1 / max(.ulpOfOne, frequency)
        let turn = context.time * drift / (2 * .pi)
        return NoiseField(
            noise: .init(basis: .wave(kind: kind, profile: profile, phase: phase + Float(turn - turn.rounded(.down)) * 2 * .pi), distortion: Float(max(0, distortion))),
            cell: CGSize(width: cell, height: cell), opacity: opacity, colors: colors, contrast: 0.5 / max(softness, 0.001), angle: angle, seed: seed
        ).drawing(in: size, context: context)
    }
}

// --- [SHAPES]

@MemberwiseInit(.public) public struct PatternGrid: DrawnEffect {
    public enum Pattern: Hashable, CaseIterable, Sendable {
        case grid
        case dots
        case checker
        case brick
        case hexagon
        case triangle

        fileprivate var record: ImagingLayout.Grid_pattern_code {
            switch self {
            case .grid: .grid_pattern_code_lines
            case .dots: .grid_pattern_code_dots
            case .checker: .grid_pattern_code_checker
            case .brick: .grid_pattern_code_brick
            case .hexagon: .grid_pattern_code_hexagon
            case .triangle: .grid_pattern_code_triangle
            }
        }
    }

    public var pattern: Pattern = .grid
    public var spacing: CGFloat = 1.0 / 8
    public var strokeWidth: CGFloat = 1.5 / 1080
    public var dotRadius: CGFloat = 0.0025
    public var color: Color? = .white.opacity(0.48)
    public var opacity: CGFloat = 1
    public var cellColor: Color? = Color(red: 0.10, green: 0.14, blue: 0.18, opacity: 0.17)
    public var alternateColor: Color? = Color(red: 0.88, green: 0.83, blue: 0.72, opacity: 0.23)
    public var widthRatio: CGFloat = 1
    public var offset: CGFloat = 0
    public var offsetPeriod: Int32 = 2
    public var squash: CGFloat = 1
    public var squashPeriod: Int32 = 0
    public var colorSpread: CGFloat = 1
    public var seed: UInt32 = 0

    public var authoredColors: Set<Color> { Set([color, cellColor, alternateColor].compactMap(\.self)) }

    private func palette(in context: EffectContext) -> [SIMD4<Float>] {
        func resolved(_ color: Color?) -> SIMD4<Float> { context.resolveColor(color, fallback: \.border, opacity: opacity.unit) }
        let ink = resolved(color)
        let first = cellColor.map(resolved) ?? (pattern == .checker ? ink : .zero)
        let second = alternateColor.map(resolved) ?? first * SIMD4(1, 1, 1, 0.25)
        return [ink, first, second]
    }

    public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        EffectDraw(ProceduralFunction.patternGrid, record(in: size.extent / Float(context.pixelLength)), colors: palette(in: context))
    }

    private func record(in pixels: SIMD2<Float>) -> Grid_layer {
        let side = max(1, pixels.min())
        let row = Float(max(.ulpOfOne, spacing)) * side
        return Grid_layer(
            frame: metal_packed_float3x2(rows: (SIMD2(1, 0), SIMD2(0, -1), SIMD2(-pixels.x, pixels.y) / 2)),
            seed: metal_seed_parameters(seed: Int32(bitPattern: seed), period: 0, stream: Grid_layer.self), pattern: pattern.record, row_height: row,
            brick_width: row * Float(max(.ulpOfOne, widthRatio)), offset: Float(offset), offset_frequency: max(0, offsetPeriod), squash: Float(max(.ulpOfOne, squash)),
            squash_frequency: max(0, squashPeriod), mortar_size: Float(max(0, pattern == .dots ? dotRadius : strokeWidth)) * side, band: 1, color_spread: Float(colorSpread.unit))
    }

    public func encode(
        source: any MTLTexture, image _: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        let palette = try GeneratedLayer.table(palette(in: context), in: context, for: source.pixelFormat, on: graph.commandQueue.device)
        let record = record(in: SIMD2(Float(destination.width), Float(destination.height)))
        try GeneratedLayer.encode(Self.self, over: source, into: destination, context: context, session: session, graph: &graph) { layer throws(RenderingError) in
            try record.passes(coloring: palette, into: layer)
        }
    }
}

@MemberwiseInit(.public) public struct ShapeComposer: DrawnEffect {
    public var cornerRadius: CGFloat = 0.045
    public var morphSmoothness: CGFloat = 0.027
    public var rimWidth: CGFloat = 0.003
    public var secondaryCenter: UnitPoint = UnitPoint(x: 0.72, y: 0.5)
    public var secondaryRadius: CGFloat = 0.09
    public var primaryColor: Color? = nil
    public var secondaryColor: Color? = nil
    public var panel: CGSize = CGSize(width: 0.7, height: 0.7)
    public var fillOpacity: CGFloat = 0
    public var copies: Scatter? = nil
    public var turn: Angle = .zero
    public var sizeSpread: CGFloat = 0
    public var edgeRoughness: CGFloat = 0
    public var edgeFrequency: Float = 2.5
    public var edgeOctaves: Double = 15
    public var edgeSeed: UInt32 = 0

    public var drivers: EffectDriver { copies?.drivers ?? .hover }
    public var authoredColors: Set<Color> { Set([primaryColor, secondaryColor].compactMap(\.self)) }

    public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        switch copies {
        case let copies?:
            let drawn = population(of: copies, in: size, context: context)
            return EffectDraw(
                ProceduralFunction.population, drawn.record, payload: drawn.outline.payload, colors: colors(in: context), images: copies.pictures(in: size), reach: copies.needsLight ? size : .zero)
        case nil: return EffectDraw(ProceduralFunction.shape, merged(in: size.extent / Float(context.pixelLength), context: context), colors: colors(in: context))
        }
    }

    private func colors(in context: EffectContext) -> [SIMD4<Float>] {
        let ink = [context.resolveColor(primaryColor, fallback: \.accent), context.resolveColor(secondaryColor, fallback: \.selection)]
        return copies == nil ? ink : ink + [ink[0]]
    }

    private func style(frame: metal_packed_float3x2, band: Float) -> Shape_layer {
        let rim = Float(max(0, rimWidth))
        return Shape_layer(
            frame: frame, gate: .field(octaves: edgeOctaves), seed: metal_seed_parameters(seed: Int32(bitPattern: edgeSeed), period: 0, stream: Shape_layer.self), band: band, outline_offset: -rim / 2,
            outline_width: rim, roughness: Float(max(0, edgeRoughness)), inverted: 0, roughness_frequency: max(0, edgeFrequency))
    }

    private func merged(in pixels: SIMD2<Float>, context: EffectContext) -> shader_shape {
        let center = context.interaction.location(resting: secondaryCenter)
        let side = max(1, pixels.min())
        let frame = metal_packed_float3x2(rows: (SIMD2(1 / side, 0), SIMD2(0, 1 / side), -pixels / (2 * side)))
        return shader_shape(
            style: style(frame: frame, band: 1 / side), half_size: SIMD2(Float(panel.width.unit), Float(panel.height.unit)) * pixels / (2 * side), corner: Float(max(0, cornerRadius)),
            disc: (SIMD2(Float(center.x), Float(center.y)) - 0.5) * pixels / side, disc_radius: Float(max(0, secondaryRadius)), melting: Float(max(.ulpOfOne, morphSmoothness)),
            fill: Float(fillOpacity.unit))
    }

    private func population(of copies: Scatter, in size: CGSize, context: EffectContext) -> (record: shader_population_field, outline: metal_field_instruction_parameters) {
        var placed = copies
        placed.attitude.turn.x += Float(turn.radians)
        placed.variation.x += log2(1 + Float(sizeSpread.unit))
        let outline = metal_field_instruction_parameters.roundedBox(half: SIMD2(Float(panel.width.unit), Float(panel.height.unit)), corner: Float(max(0, cornerRadius)))
        let record = shader_population_field(
            elements: placed.record(at: context.time, stream: ShapeComposer.self), clusters: .init(), cluster: .init(),
            sprite: population_sprite(
                program: metal_field_program_parameters(count: 1, depth: 1), style: style(frame: .identity, band: 1 / Float(max(1, size.extent.min()))),
                radius: hypot(outline.reach.x, outline.reach.y), softness: 0, additivity: 0, colors: 2))
        return (record, outline)
    }

    public func encode(
        source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        switch copies {
        case let copies?:
            let drawn = population(of: copies, in: context.size(of: destination), context: context)
            try GeneratedLayer.encode(
                Self.self, population: drawn.record, outline: drawn.outline.payload, colors: colors(in: context), pictures: image, over: source, into: destination, context: context, session: session,
                graph: &graph)
        case nil:
            let shape = merged(in: SIMD2(Float(source.width), Float(source.height)), context: context)
            let (across, down, origin) = shape.style.frame.rows
            let program = try ImageDistanceProgram([
                metal_field_instruction_parameters(operation: .box, frame: shape.style.frame, first: SIMD4(shape.half_size.x, shape.half_size.y, shape.corner, 0), second: .zero),
                metal_field_instruction_parameters(
                    operation: .ellipse, frame: metal_packed_float3x2(rows: (across, down, origin - shape.disc)), first: SIMD4(shape.disc_radius, shape.disc_radius, 2, 0), second: .zero),
                metal_field_instruction_parameters(operation: .union, frame: .identity, first: SIMD4(shape.melting, 0, 0, 0), second: .zero)
            ])
            let distances = try session.resources(of: shader_shape.self, for: (source.width, source.height), in: graph) { allocator throws(RenderingError) in
                try allocator.texture(width: source.width, height: source.height, pixelFormat: .rg32Float, label: "Effects.Shape")
            }
            let ink = colors(in: context)
            let palette = try GeneratedLayer.table([ink[0] * SIMD4(1, 1, 1, shape.fill), ink[0]], in: context, for: source.pixelFormat, on: graph.commandQueue.device)
            try GeneratedLayer.encode(Self.self, over: source, into: destination, context: context, session: session, graph: &graph) { layer throws(RenderingError) in
                try program.distances(into: distances) + ImageShapeLayer.paint(distances, colors: palette, settings: shape.style, into: layer)
            }
        }
    }
}

// --- [REACTION]

@MemberwiseInit(.public) public struct ReactionDiffusion: DrawnEffect {
    private static let label = "Effects.ReactionDiffusion"

    public var spots: Scatter = Scatter(spacing: 1.0 / 6, size: 0.03, density: 1, seed: 15)
    public var feedRate: Varying = 0.055
    public var killRate: Varying = 0.062
    public var diffusionA: CGFloat = 1
    public var diffusionB: CGFloat = 0.5
    public var opacity: CGFloat = 0.75
    public var primaryColor: Color? = nil
    public var secondaryColor: Color? = nil
    public var cells: Int = 256
    public var rate: Double = 51

    public var drivers: EffectDriver { .clock }
    public var authoredColors: Set<Color> { Set([primaryColor, secondaryColor].compactMap(\.self)) }

    public func passes(context _: EffectContext, budget _: EffectBudget) -> [EffectPass] {
        [
            .surface(
                .overlay, configuration: .init(drawableAccess: .shaderReadWrite),
                pipelines: [.compute("field_reaction_diffusion_seed"), .compute("field_reaction_diffusion"), .compute("field_reaction_diffusion_display")]
            ) { graph, drawable, _, _, live, budget, session throws(RenderingError) in
                let output = drawable.texture
                let scale = min(1, Double(max(1, cells)) / Double(min(output.width, output.height)))
                let field = try encodeStep(
                    session: session, width: max(1, Int(Double(output.width) * scale)), height: max(1, Int(Double(output.height) * scale)), context: live, budget: budget, into: &graph)
                let colors = [live.resolveColor(primaryColor, fallback: \.accent), live.resolveColor(secondaryColor, fallback: \.canvas)].map { color in
                    EffectDraw.stored(color, in: live, for: output.pixelFormat) * Float(opacity.unit)
                }
                try EffectLibrary.encode([EffectLibrary.pass("field_reaction_diffusion_display", textures: [output, field], buffers: colors.map { .value($0) })], into: &graph)
            }
        ]
    }

    public func draw(in _: CGSize, context _: EffectContext, budget _: EffectBudget) -> EffectDraw { .unchanged }

    public func encode(
        source: any MTLTexture, image _: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session _: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        try destination.requireExtent(of: [source])
        let pass = EffectLibrary.pass("field_reaction_diffusion", textures: [destination, source], buffers: [.value(try uniforms(context: context, budget: budget))])
        try EffectLibrary.encode([pass], into: &graph, label: Self.label)
    }

    public func encodeStep(
        session: ComputeEffectSession, width: Int, height: Int, context: EffectContext, budget: EffectBudget, into graph: inout PassGraph, pixelFormat: MTLPixelFormat = .rg32Float
    ) throws(RenderingError) -> any MTLTexture {
        try RenderingError.require([.rg16Float, .rg32Float, .rgba16Float, .rgba32Float].contains(pixelFormat), .pixelFormat(pixelFormat))
        try RenderingError.require(spots.pictures(in: CGSize(width: width, height: height)).isEmpty, .requiredInput)
        let field = try session.resources(of: Self.self, for: (width, height, pixelFormat, spots), in: graph) { allocator throws(RenderingError) in
            let first = try allocator.texture(width: width, height: height, pixelFormat: pixelFormat, label: Self.label)
            let second = try allocator.texture(width: width, height: height, pixelFormat: pixelFormat, label: Self.label)
            return (exchange: TextureExchange(first, second), seeds: try allocator.seedArguments(MTLSize(width: width, height: height, depth: 1), label: Self.label))
        }
        let settings = try uniforms(context: context, budget: budget)
        let (current, next) = graph.exchange(field.exchange)
        let initialize = EffectLibrary.seed("field_reaction_diffusion_seed", arguments: field.seeds, textures: [current], buffers: [.value(spots.record(at: context.time))])
        let simulate = EffectLibrary.pass("field_reaction_diffusion", textures: [next, current], buffers: [.value(settings)])
        try EffectLibrary.encode([initialize, simulate], into: &graph, label: Self.label, retiring: field.seeds)
        return next
    }

    private func uniforms(context: EffectContext, budget: EffectBudget) throws(RenderingError) -> shader_reaction_diffusion_uniforms {
        try RenderingError.require(feedRate.follows?.readsPicture != true && killRate.follows?.readsPicture != true, .requiredInput)
        let feed = Varying(min(max(feedRate.value, 0), 1), follows: feedRate.follows, least: feedRate.least).record(at: context.time)
        let kill = Varying(min(max(killRate.value, 0), 1), follows: killRate.follows, least: killRate.least).record(at: context.time)
        let diffusion = SIMD2(Float(max(0, diffusionA)), Float(max(0, diffusionB)))
        let stable = 1 / max(1, max(diffusion.x, diffusion.y) + feed.value + kill.value)
        let elapsed = Float(max(0, rate) * (context.frameTiming?.elapsed ?? 1.0 / 60))
        return shader_reaction_diffusion_uniforms(feed_rate: feed, kill_rate: kill, diffusion_a: diffusion.x, diffusion_b: diffusion.y, delta_time: budget.isPaused ? 0 : min(elapsed, stable))
    }
}

// --- [LIGHTNING]

@MemberwiseInit(.public) public struct Lightning: DrawnEffect {
    public var start: UnitPoint = UnitPoint(x: 0.5, y: 0)
    public var end: UnitPoint = UnitPoint(x: 0.5, y: 1)
    public var thickness: Float = 0.00085
    public var jitter: Float = 0.36
    public var roughness: Float = 0.58
    public var depth: Int? = nil
    public var branches: Int = 16
    public var branchChance: Float = 0.68
    public var branchReach: Float = 0.46
    public var spread: Angle = .radians(0.5)
    public var taper: Float = 0.48
    public var flashesPerSecond: Double = 1
    public var strokes: Int = 3
    public var glowReach: Float = 0.045
    public var glowStops: Float? = -1.7
    public var glowFalloff: Float = 1
    public var radiance: Float = 2.4
    public var sceneFlash: Float = 0
    public var coreColor: Color? = .white
    public var glowColor: Color? = Color(.sRGBLinear, red: 0.1, green: 0.24, blue: 1)
    public var seed: UInt32 = 0

    public var drivers: EffectDriver { flashesPerSecond > 0 ? .clock : [] }
    public var authoredColors: Set<Color> { Set([coreColor, glowColor].compactMap(\.self)) }
    public var withoutFlashes: Self { with { bolt in bolt.flashesPerSecond = 0 } }

    private func colors(in context: EffectContext) -> [SIMD4<Float>] { [context.resolveColor(coreColor, fallback: \.primaryInk), context.resolveColor(glowColor, fallback: \.accent)] }

    public func draw(in size: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
        EffectDraw(ProceduralFunction.lightning, record(in: size, pixel: Float(context.pixelLength), at: context.time), colors: colors(in: context))
    }

    private func record(in size: CGSize, pixel: Float, at time: Double) -> shader_lightning {
        let levels = Int(Bolt_limit.bolt_limit_levels.rawValue)
        let extent = SIMD2(Float(size.width), Float(size.height))
        let unit = 1 / max(1, min(extent.x, extent.y))
        let first = SIMD2(Float(start.x), Float(start.y)) * extent
        let last = SIMD2(Float(end.x), Float(end.y)) * extent
        let center = (first + last) * 0.5
        let axis = last - first
        let length = hypot(axis.x, axis.y)
        let direction = length > 0 ? axis / length : SIMD2(0, 1)
        let horizontal = SIMD2(direction.y, -direction.x)
        let row = SIMD2(horizontal.x, -direction.x) * unit
        let column = SIMD2(horizontal.y, -direction.y) * unit
        let frame = metal_packed_float3x2(rows: (row * pixel, column * pixel, -row * center.x - column * center.y))
        let clock = max(0, flashesPerSecond) * time
        let turn = clock.isFinite ? clock : 0
        let event = floor(turn)
        let stroke = (turn - event) * Double(max(1, strokes))
        let pulse = Float(1 - (stroke - floor(stroke)))
        let path = Bolt_path(
            length: length * unit * 0.5, thickness: max(0, thickness), displacement: max(0, jitter), reach: max(0, branchReach), spread: Float(spread.radians), taper: min(max(taper, 0), 1), clock: 0,
            depth: Int32(min(max(depth ?? levels, 0), levels)), seed: .init(seed: Int32(bitPattern: seed), period: Float(event).bitPattern, stream: Bolt_path.self),
            roughness: min(max(roughness, 0), 1), chance: min(max(branchChance, 0), 1))
        let halo = glowStops == nil ? 0 : max(0, glowReach)
        let gain = glowStops.map { exp2(min(max($0, -24), 24)) } ?? 0
        let falloff = max(0.01, glowFalloff)
        let peak = exp2(min(max(radiance, -24), 24)) * pulse
        let support = path.thickness * 0.5 + halo * max(1, log(max(1, peak * gain * Float(UInt16.max))) / falloff)
        return shader_lightning(
            path: path, field: Bolt_field(frame: frame, reach: halo / falloff, gain: gain), support: support, radiance: peak, flash: exp2(min(max(sceneFlash, -24), 24) * pulse),
            branches: path.reach > 0 && path.taper > 0 && path.chance > 0 ? UInt32(min(max(branches, 0), (1 << levels) - 1)) : 0)
    }

    public func encode(
        source: any MTLTexture, image _: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        try destination.requireExtent(of: [source])
        let settings = record(in: context.size(of: destination), pixel: Float(context.pixelLength), at: context.time)
        let frame = shader_effect_frame(context, in: destination.pixelFormat, size: MemoryLayout<shader_lightning>.size)
        let (width, height) = (destination.width, destination.height)
        let active = settings.path.length > 0 && settings.path.thickness > 0 && settings.radiance > 0
        let field: (any MTLTexture)? =
            active
            ? try session.resources(of: Self.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
                try allocator.texture(width: width, height: height, pixelFormat: .rg32Float, label: "Effects.Bolt")
            } : nil
        let bolt: [Pass] =
            try field.map { texture throws(RenderingError) in
                try ImageShapeLayer.bolt(settings.path, field: Bolt_field(frame: settings.field.frame, reach: 0, gain: 0), branches: Int(settings.branches), into: texture)
            } ?? []
        let space = context.destination.stored(in: destination.pixelFormat).linear
        let palette = colors(in: context).map { ink in
            let light = EffectContext.convertLinearDisplayP3(ink, to: space)
            return SIMD4(light.x * light.w, light.y * light.w, light.z * light.w, light.w)
        }
        let input = context.destination.stored(in: source.pixelFormat).displayEncoding
        let join = EffectLibrary.pass("lightning_field", textures: [destination, source, field], buffers: [.value(frame), .value(settings), .array(palette), .value(input)])
        try EffectLibrary.encode(bolt + [join], into: &graph, label: "Lightning")
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGFloat { fileprivate var unit: Self { Swift.min(Swift.max(self, 0), 1) } }

extension metal_packed_float3x2 { internal static let identity = Self(rows: (SIMD2(1, 0), SIMD2(0, 1), .zero)) }

extension population_sprite {
    internal init(
        program: metal_field_program_parameters = .init(), style: Shape_layer = .init(), lens: population_lens = .init(), wind: population_wind = .init(), radius: Float = 1, softness: Float = 0,
        thinness: Float = 0.04, additivity: Float = 0, crowding: Float = 0, colors: UInt32
    ) {
        self.init(
            frame: .identity, within: .identity, extent: .zero, program: program, style: style, lens: lens, wind: wind, radius: radius, softness: softness, thinness: thinness, additivity: additivity,
            crowding: crowding, colors: colors, whole: 0)
    }
}

extension SurfaceEffect where Self == ThemeBackdrop { public static var themeBackdrop: Self { Self() } }

extension SurfaceEffect where Self == Mist { public static var mist: Self { Self() } }

extension SurfaceEffect where Self == NoiseField { public static var noiseField: Self { Self() } }

extension SurfaceEffect where Self == Plasma { public static var plasma: Self { Self() } }

extension SurfaceEffect where Self == PlasmaBands { public static var plasmaBands: Self { Self() } }

extension SurfaceEffect where Self == PatternGrid { public static var patternGrid: Self { Self() } }

extension SurfaceEffect where Self == ShapeComposer { public static var shapeComposer: Self { Self() } }

extension SurfaceEffect where Self == ReactionDiffusion { public static var reactionDiffusion: Self { Self() } }

extension SurfaceEffect where Self == Lightning {
    public static var lightning: Self { Self() }
    public static var branchyLightning: Self { Self(jitter: 0.22, roughness: 0.65, branches: 15, branchChance: 0.65, spread: .radians(0.74)) }
}

extension metal_noise_source_parameters {
    static func field(octaves: Double, scale: CGFloat = 1, evolution: Double = 0, roughness: Float = 0.5) -> Self {
        let size = max(scale, 0.001)
        let noise = WarpEffect.Noise(octaves: .init(detail: Float(octaves - 1), roughness: roughness))
        return noise.layout(cell: CGSize(width: size, height: size), rise: 0, evolution: evolution, time: 1)
    }
}

extension Fog_layer {
    public init(
        view: metal_depth_view, visibilityMeters: Float = 300, startsAtMeters: Float = 10, endsAtMeters: Float = .infinity, density: Float = 1, least: Float = 0, scaleHeightMeters: Float? = nil,
        up: SIMD3<Float> = SIMD3(0, 1, 0), sun: SIMD3<Float> = SIMD3(0, 1, 0), sunGlow: Float = 0, forward: Float = 0.76, variation: Float = 0, noise: metal_noise_source_parameters? = nil,
        seed: UInt32 = 0
    ) throws(RenderingError) {
        let height = scaleHeightMeters ?? .infinity
        let vertical = (up * up).sum().squareRoot()
        let solar = (sun * sun).sum().squareRoot()
        try RenderingError.require(
            visibilityMeters.isFinite && visibilityMeters > 0 && height > 0 && vertical.isFinite && vertical > 0 && sunGlow.isFinite && sunGlow >= 0 && (sunGlow == 0 || (solar.isFinite && solar > 0))
                && forward > -1 && forward < 1 && density >= 0 && (-1...1).contains(least), .parameters)
        let extent = SIMD2(Float(view.camera.lens.width), Float(view.camera.lens.height))
        let side = max(1, extent.min())
        let frame = metal_packed_float3x2(rows: (SIMD2(1 / side, 0), SIMD2(0, -1 / side), SIMD2(-extent.x, extent.y) / (2 * side)))
        let normal = up / vertical
        let light = sunGlow > 0 ? sun / solar : .zero
        self.init(
            density: .init(coverage: .init(), value: density, least: least), view: view, noise: noise ?? .field(octaves: 4, roughness: 0.2), frame: frame,
            seed: metal_seed_parameters(seed: Int32(bitPattern: seed), period: 0, stream: Fog_layer.self), start: startsAtMeters, extinction: log(20) / visibilityMeters, cutoff: endsAtMeters,
            variation: variation, falloff: 1 / height, up: .init(x: normal.x, y: normal.y, z: normal.z), sun: .init(x: light.x, y: light.y, z: light.z), glow: sunGlow, forward: forward)
    }
}
