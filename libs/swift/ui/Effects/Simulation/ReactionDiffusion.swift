public import CoreGraphics
internal import EffectsLayout
internal import Imaging
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ReactionDiffusion: DrawnEffect {
    private static let label = "Effects.ReactionDiffusion"
    private static let mostRounds = 63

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
    public var clock: SimulationClock = .init()

    public var drivers: EffectDriver { .clock }
    public var authoredColors: Set<Color> { Set([primaryColor, secondaryColor].compactMap(\.self)) }

    public func passes(context _: EffectContext, budget _: EffectBudget) -> [EffectPass] {
        [
            .surface(
                .overlay, configuration: .init(drawableAccess: .shaderReadWrite),
                pipelines: [.compute("field_reaction_diffusion_seed"), .compute("field_reaction_diffusion"), .compute("field_reaction_diffusion_display")]
            ) { textures, frame, graph throws(RenderingError) in
                let output = textures.destination
                let field = try field(over: output, startingFrom: nil, session: textures.session, in: frame, into: &graph)
                let inks = inks(in: frame.context).map { ink in EffectDraw.stored(ink, in: frame.context, for: output.pixelFormat) * Float(opacity.unit) }
                try EffectLibrary.encode([Self.display(field, in: inks, into: output)], into: &graph)
            }
        ]
    }

    public func draw(in _: EffectFrame) -> EffectDraw { .unchanged }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let field = try field(over: source, startingFrom: source, session: textures.session, in: frame, into: &graph)
        let space = frame.context.destination.stored(in: source.pixelFormat).linear
        let inks = inks(in: frame.context).map { ink in
            let light = EffectContext.convertLinearDisplayP3(ink, to: space)
            return light * SIMD4(light.w, light.w, light.w, 1) * Float(opacity.unit)
        }
        try GeneratedLayer.encode(Self.self, over: source, into: textures.destination, context: frame.context, session: textures.session, graph: &graph) { layer throws(RenderingError) in
            [Self.display(field, in: inks, into: layer)]
        }
    }

    public func field(
        width: Int, height: Int, startingFrom picture: (any MTLTexture)? = nil, session: ComputeEffectSession, in frame: EffectFrame, into graph: inout PassGraph,
        pixelFormat: MTLPixelFormat = .rg32Float
    ) throws(RenderingError) -> any MTLTexture {
        try RenderingError.require([.rg16Float, .rg32Float, .rgba16Float, .rgba32Float].contains(pixelFormat), .pixelFormat(pixelFormat))
        try RenderingError.require(!spots.readsPicture && (!spots.needsLight || picture != nil), .requiredInput)
        try RenderingError.require(feedRate.follows?.readsPicture != true && killRate.follows?.readsPicture != true, .requiredInput)
        let encoding = frame.context.destination.stored(in: picture?.pixelFormat ?? pixelFormat).displayEncoding
        let (levels, last, _) = try session.evolve(
            Self.self, for: (width, height, pixelFormat, spots), clock: clock, in: frame, into: &graph,
            make: { allocator throws(RenderingError) in
                try (0..<2).map { _ throws(RenderingError) in try allocator.texture(width: width, height: height, pixelFormat: pixelFormat, label: Self.label) }
            },
            step: { levels, step, graph throws(RenderingError) in
                try EffectLibrary.encode(passes(of: step, between: levels, startingFrom: picture, encoded: encoding), into: &graph, label: Self.label)
            })
        return levels[last.index % levels.count]
    }

    private func field(
        over output: any MTLTexture, startingFrom picture: (any MTLTexture)?, session: ComputeEffectSession, in frame: EffectFrame, into graph: inout PassGraph
    ) throws(RenderingError) -> any MTLTexture {
        let scale = min(1, Double(max(1, cells)) / Double(min(output.width, output.height)))
        return try field(
            width: max(1, Int(Double(output.width) * scale)), height: max(1, Int(Double(output.height) * scale)), startingFrom: picture, session: session, in: frame, into: &graph)
    }

    private func inks(in context: EffectContext) -> [SIMD4<Float>] { [context.resolveColor(primaryColor, fallback: \.accent), context.resolveColor(secondaryColor, fallback: \.canvas)] }

    private static func display(_ field: any MTLTexture, in inks: [SIMD4<Float>], into output: any MTLTexture) -> Pass {
        EffectLibrary.pass("field_reaction_diffusion_display", textures: [output, field], buffers: inks.map { .value($0) })
    }

    private func passes(
        of step: SimulationStep, between levels: [any MTLTexture], startingFrom picture: (any MTLTexture)?, encoded encoding: shading_color_encoding
    ) throws(RenderingError) -> [Pass] {
        switch step.index {
        case 0: return [EffectLibrary.pass("field_reaction_diffusion_seed", textures: [levels[0], picture], buffers: [.value(spots.record(at: step.time)), .value(encoding)])]
        default:
            let feed = Varying(min(max(feedRate.value, 0), 1), follows: feedRate.follows, least: feedRate.least).record(at: step.time)
            let kill = Varying(min(max(killRate.value, 0), 1), follows: killRate.follows, least: killRate.least).record(at: step.time)
            let diffusion = SIMD2(Float(max(0, diffusionA)), Float(max(0, diffusionB)))
            let growth = max(0, rate) * step.seconds
            let needed = growth * Double(max(1, max(diffusion.x, diffusion.y) + feed.value + kill.value))
            try RenderingError.require(needed.isFinite, .parameters)
            try RenderingError.require(needed <= Double(Self.mostRounds), .capacity(Int(min(needed, 1e18)), limit: Self.mostRounds))
            let rounds = max(1, Int(needed.rounded(.up))) | 1
            let settings = shader_reaction_diffusion_uniforms(feed_rate: feed, kill_rate: kill, diffusion_a: diffusion.x, diffusion_b: diffusion.y, delta_time: Float(growth / Double(rounds)))
            return (0..<rounds).map { round in
                EffectLibrary.pass("field_reaction_diffusion", textures: [levels[(step.index + round) % 2], levels[(step.index + round + 1) % 2]], buffers: [.value(settings)])
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == ReactionDiffusion { public static var reactionDiffusion: Self { Self() } }
