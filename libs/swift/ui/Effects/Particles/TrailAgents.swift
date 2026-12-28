public import EffectsLayout
internal import Encoding
internal import Foundation
internal import Imaging
public import Interface
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct TrailAgents: SurfaceEffect, ComputeEffect, FieldSource, Simulated {
    public enum Reading: String, Codable, Hashable, Sendable { case density }

    private struct State: Sendable {
        let agents: any MTLBuffer
        let deposits: any MTLBuffer
        let trails: [any MTLTexture]
    }

    @Init(label: "_") public var trails: effect_trails = .slime
    public var span: EffectLength = .share(1)
    public var count: Int = 1 << 16
    public var food: Field? = nil
    public var color: EffectColor = .theme(\.accent)
    public var starts: Scatter? = Scatter(spacing: 0.24, size: 0.018, density: 0.6, evenness: 0.2, levels: 2, growth: 0.65)
    public var cells: Int = 1080
    public var clock: SimulationClock = .init()
    public var seed: UInt32 = 0
    public var id: Int = 0

    public var drivers: EffectDriver { EffectDriver([food?.drivers, starts?.drivers].compactMap(\.self)).union(.clock) }
    public var authoredColors: [EffectColor] { [color] }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { trails.refusals }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(count)
        hasher.combine(seed)
        hasher.combine(id)
    }

    public func passes(context _: EffectContext, budget _: EffectBudget) -> [EffectPass] { [.drawn(by: self)] }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let space = frame.context.working(for: textures.destination)
        try textures.lit(in: space.displayEncoding, of: frame, label: "Effects.TrailAgents", into: &graph) { light, picture, graph throws(RenderingError) in
            let level = try field(.density, of: textures, in: frame, into: &graph)
            let ink = Field.value(exp(Float(-1))).combined(.power, with: level).inverted.combined(.product, with: .value(frame.context.light(color, in: space)))
            try graph.write([FieldTarget(ink.covering(light), into: picture)], over: FieldBox(SIMD2(1, 1)), of: textures, in: frame)
        }
    }

    // --- [STEPS]

    public func field(_: Reading, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Field {
        let grid = try SimulationSpace(cells: cells, across: .periodic, down: .periodic).grid(in: frame)
        let (width, height, device, extent) = (grid.cells.x, grid.cells.y, graph.commandQueue.device, frame.bounds.size.extent)
        let limit = min(Int(UInt32.max), device.maxBufferLength / MemoryLayout<SIMD4<Float>>.stride)
        try RenderingError.require((1...limit).contains(count), .capacity(count, limit: limit))
        let content = try textures.content(for: [food] + (starts?.followed ?? []), in: frame, into: &graph)
        let (state, last, share) = try textures.session.shared.instance(id).evolve(
            Self.self, for: (count, seed, starts), over: [width, height], clock: clock, to: frame.context.time, into: &graph,
            make: { allocator throws(RenderingError) in
                State(
                    agents: try allocator.buffer(of: SIMD4<Float>.self, count: count, label: "Trails.Agents"),
                    deposits: try allocator.buffer(of: UInt32.self, count: width * height, label: "Trails.Deposits"),
                    trails: try (0..<2).map { _ throws(RenderingError) in try allocator.texture(width: width, height: height, pixelFormat: .r32Float, label: "Trails.History") })
            },
            step: { state, step, graph throws(RenderingError) in
                let trod = step.states(in: state.trails)
                let points = Pass.Grid.threads(MTLSize(width: count, height: 1, depth: 1))
                switch step.index {
                case 0:
                    let births = try starts.arguments(at: frame.context.looped(step).time, over: extent, reading: content, stream: "trail-agents", on: device) { made throws(RenderingError) in
                        try graph.standing(for: made, in: textures, of: frame.at(step.time))
                    }
                    try graph.write([FieldTarget(.value(0), into: trod.after)], over: FieldBox(SIMD2(1, 1)), of: textures, in: frame)
                    try EffectLibrary.encode(
                        [EffectLibrary.pass("effect_trails_seed", textures: [trod.after], buffers: [.buffer(state.agents), .value(seed)] + births, grid: points)], into: &graph,
                        label: "Effects.TrailAgents")
                default:
                    let fed = try food.map { food throws(RenderingError) in
                        let fed = try graph.effectTexture(like: trod.after, format: .r16Float, label: "Trails.Food")
                        try graph.write([FieldTarget(food, into: fed)], over: FieldBox(extent), at: step, showing: content, of: textures, in: frame)
                        return fed
                    }
                    let scale = frame.points(span) * Double(min(width, height)) / Double(extent.min())
                    let walk = effect_trails_step(trails: trails.held, scale: Float(scale), interval: Float(step.seconds), seed: seed, index: UInt32(truncatingIfNeeded: step.index))
                    let passes = [
                        Pass.fill(state.deposits, range: 0..<state.deposits.length, value: 0),
                        EffectLibrary.pass("effect_trails_walk", textures: [trod.before, fed], buffers: [.buffer(state.agents), .buffer(state.deposits), .value(walk)], grid: points),
                        EffectLibrary.pass("effect_trails_spread", textures: [trod.after, trod.before], buffers: [.buffer(state.deposits), .value(walk)])
                    ]
                    try EffectLibrary.encode(passes, into: &graph, label: "Effects.TrailAgents")
                }
            })
        return grid.field(of: last.states(in: state.trails), share: share, lanes: 0..<1, unit: parameter_unit_one)
    }
}
