public import Color
public import EffectsLayout
internal import Encoding
internal import Foundation
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import ParametersLayout
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct TrailAgents: SurfaceEffect, ComputeEffect, FieldSource, Simulated {
    public enum Reading: String, Codable, Hashable, Sendable { case density }

    @Init(label: "_") public var trails: effect_trails = .slime
    public var span: EffectLength = .share(1)
    public var count: Int = 1 << 16
    public var food: Field? = nil
    public var color: EffectColor = .theme(.accent)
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

    public func passes(in _: EffectFrame) -> [EffectPass] { [.drawn(by: self)] }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try textures.inked(by: authoredColors, in: frame, label: "Effects.TrailAgents", into: &graph) { inks, graph throws(RenderingError) in
            let level = try field(.density, of: textures, in: frame, into: &graph)
            return Field.value(exp(Float(-1))).combined(.power, with: level).inverted.combined(.product, with: .value(inks[0]))
        }
    }

    // --- [STEPS]

    public func field(_: Reading, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Field {
        let grid = try SimulationSpace(cells: cells, across: .periodic, down: .periodic).grid(in: frame)
        let (size, extent) = (SIMD2(grid.cells.x, grid.cells.y), frame.bounds.size.extent)
        let scale = frame.points(span) * Double(size.min()) / Double(extent.min())
        try RenderingError.require(count: count, within: 1...Int(UInt32.max), at: "count", of: "agents")
        let content = try textures.content(for: [food] + (starts?.followed ?? []), in: frame, into: &graph)
        func plan(_ step: SimulationStep, on stream: Pass.Plan.Stream, reading: [effect_trails_role: Pass.Plan.Resource] = [:], from starts: LoweredRecord? = nil) -> Pass.Plan {
            let walk = effect_trails_step(
                trails: trails.held, scale: Float(scale), interval: Float(step.seconds), seed: seed, index: UInt32(truncatingIfNeeded: step.index), count: UInt32(count))
            return Pass.Plan(size: size, reading: reading, stream: stream, step: step.index, library: .bundle(EffectLibrary.bundle)) { request, storage, bytes, refusal in
                let sites = starts.map { starts in unsafe starts.bytes.withUnsafeBytes { data in unsafe data.loadUnaligned(as: shading_scatter_settings.self) } } ?? shading_scatter_settings()
                return unsafe (starts?.chain ?? Data()).withUnsafeBytes { chain in
                    var scene = unsafe effect_trails_scene(step: walk, span: extent, starts: sites, fields: chain.isEmpty ? nil : chain.baseAddress)
                    return unsafe effect_trails_plan(&scene, request, storage, bytes, refusal)
                }
            }
        }
        let grown = try textures.session.solver(Self.self, as: id, of: .init(ComputeEffectSession.RecordKey(trails), span, count, food, starts, cells, clock, seed), in: &graph).evolve(
            Self.self, for: .init(count, seed, starts), over: [size.x, size.y], clock: clock, to: frame.context.time, into: &graph,
            make: { allocator throws(RenderingError) in try allocator.stream { stream in plan(.first, on: stream) } },
            step: { stream, step, graph throws(RenderingError) in
                switch step.index {
                case 0:
                    let (sites, pictures) = try starts.lowered(at: frame.context.looped(step).time, over: extent, reading: content, stream: "trail-agents", on: graph.commandQueue.device) {
                        made throws(RenderingError) in try graph.standing(for: made, in: textures, of: frame.at(step.time))
                    }
                    return [.plan(plan(step, on: stream, reading: try effect_trails_role.followed.resources(following: pictures), from: sites))]
                default:
                    let fed = try food.map { food throws(RenderingError) in
                        let fed = try graph.effectTexture(like: textures.destination, size: size, format: .r16Float, label: "Trails.Food")
                        try graph.write([FieldTarget(food, into: fed)], over: FieldBox(extent), at: step, showing: content, of: textures, in: frame)
                        return fed
                    }
                    return [.plan(plan(step, on: stream, reading: fed.map { fed in [effect_trails_role.food: .texture(fed)] } ?? [:]))]
                }
            })
        return grid.field(of: try grown.state.recorded(in: graph).textures(of: effect_trails_role.density, at: grown.last), share: grown.share, lanes: 0..<1, unit: parameter_unit_one)
    }
}
