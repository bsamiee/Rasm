internal import CoreGraphics
internal import Darwin
internal import EffectsLayout
public import Interface
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct TrailAgents: SurfaceEffect, ComputeEffect, FieldSource {
    public enum Reading: Hashable, Sendable { case density }

    private struct State: Sendable {
        let agents: any MTLBuffer
        let deposits: any MTLBuffer
        let trails: [any MTLTexture]
    }

    private struct Trod {
        let grid: SimulationSpace.Grid
        let trails: (before: any MTLTexture, after: any MTLTexture)
        let share: Double
    }

    public var count: Int = 1 << 16
    public var food: Field? = nil
    public var color: EffectColor = .theme(\.accent)
    public var sensorDistance: EffectLength = .share(8.0 / 1080)
    public var sensorAngle: Angle = .degrees(45)
    public var turnPerSecond: Angle = .radians(12)
    public var distancePerSecond: EffectLength = .share(48.0 / 1080)
    public var foodWeight: Double = 1
    public var depositsPerSecond: Double = 10
    public var decayPerSecond: Double = 0.6
    public var diffusionPerSecond: Double = 7
    public var diffusionRadius: EffectLength = .share(1.0 / 1080)
    public var angularDiffusion: Double = 0
    public var starts: Scatter? = Scatter(spacing: 0.24, size: 0.018, density: 0.6, evenness: 0.2, levels: 2, growth: 0.65)
    public var cells: Int = 1080
    public var clock: SimulationClock = .init()
    public var seed: UInt32 = 0
    public var id: Int = 0

    public var drivers: EffectDriver { EffectDriver([food?.drivers, starts?.drivers].compactMap(\.self)).union(.clock) }
    public var authoredColors: [EffectColor] { [color] }

    public func passes(context _: EffectContext, budget _: EffectBudget) -> [EffectPass] { [.drawn(by: self)] }

    // --- [READING]

    public func field(_: Reading, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Field {
        let trod = try trod(from: textures, in: frame, into: &graph)
        return trod.grid.field(of: trod.trails, share: trod.share, lanes: 0..<1, unit: parameter_unit_one)
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let space = frame.context.working(for: textures.destination)
        let light = try textures.source.map { _ throws(RenderingError) in try textures.working(in: space.displayEncoding, of: frame, into: &graph).picture }
        let trod = try trod(from: textures, in: frame, into: &graph)
        let picture = try graph.effectTexture(like: textures.destination, format: .rgba16Float, label: "Effects.TrailAgents")
        let ink = frame.context.straight(color, in: space)
        let drawn = EffectLibrary.pass("trail_agents_ink", textures: [picture, trod.trails.before, trod.trails.after, light], buffers: [.value(Float(trod.share)), .value(ink)])
        try EffectLibrary.encode([drawn], into: &graph, label: "Effects.TrailAgents")
        try textures.present(picture, as: metal_pixel_encoding(encoding: space.displayEncoding, alpha: .premultiplied), in: frame, into: &graph)
    }

    // --- [STEPS]

    private func trod(from textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Trod {
        let grid = try SimulationSpace(cells: cells, across: .periodic, down: .periodic).grid(in: frame)
        let (width, height, device) = (grid.cells.x, grid.cells.y, graph.commandQueue.device)
        let numbers = [
            frame.points(sensorDistance), sensorAngle.radians, turnPerSecond.radians, frame.points(distancePerSecond), foodWeight, depositsPerSecond, decayPerSecond, diffusionPerSecond,
            frame.points(diffusionRadius), angularDiffusion
        ]
        try RenderingError.require(numbers.allSatisfy { number in number.isFinite && number >= 0 }, .parameters)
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
                func standing(for made: any PictureSource) throws(RenderingError) -> any MTLTexture { try graph.standing(for: made, in: textures, of: frame.at(step.time)) }
                let trails = step.states(in: state.trails)
                let points = Pass.Grid.threads(MTLSize(width: count, height: 1, depth: 1))
                let passes: [Pass]
                switch step.index {
                case 0:
                    let births = try starts.arguments(at: frame.context.looped(step).time, over: frame.bounds.size.extent, reading: content, stream: "trail-agents", on: device, made: standing)
                    let placed = EffectLibrary.pass("trail_agents_seed", textures: [trails.after], buffers: [.buffer(state.agents), .value(seed)] + births, grid: points)
                    passes = [placed] + (try Pass.fields([FieldTarget(.value(0), into: trails.after)], over: FieldBox(SIMD2(1, 1))).passes)
                default:
                    let fed = try food.map { food throws(RenderingError) in
                        let fed = try graph.effectTexture(like: trails.after, format: .r16Float, label: "Trails.Food")
                        let laid = try Pass.fields([FieldTarget(food, into: fed)], over: FieldBox(frame.bounds.size.extent), time: frame.context.looped(step).time, shutter: step.seconds, content: content, made: standing)
                        try graph.encode(laid.passes)
                        return fed
                    }
                    passes = moved(state, along: trails, toward: fed, over: step, cell: Double(min(width, height)) / Double(frame.bounds.size.extent.min()), in: frame, on: points)
                }
                try EffectLibrary.encode(passes, into: &graph, label: "Effects.TrailAgents")
            })
        return Trod(grid: grid, trails: last.states(in: state.trails), share: share)
    }

    private func moved(
        _ state: State, along trails: (before: any MTLTexture, after: any MTLTexture), toward food: (any MTLTexture)?, over step: SimulationStep, cell: Double, in frame: EffectFrame, on points: Pass.Grid
    ) -> [Pass] {
        let sensing = SIMD4(
            Float(frame.points(sensorDistance) * cell), Float(sensorAngle.radians), Float(turnPerSecond.radians * step.seconds), food == nil ? 0 : Float(foodWeight))
        let most = Float(min(Int(UInt32.max) / count, 1 << (Float.significandBitCount + 1)))
        let motion = SIMD4(
            Float(frame.points(distancePerSecond) * cell * step.seconds), Float(min(depositsPerSecond * step.seconds, Double(most))), most, Float((6 * angularDiffusion * step.seconds).squareRoot()))
        let relaxation = SIMD3(Float(exp(-decayPerSecond * step.seconds)), Float(-expm1(-diffusionPerSecond * step.seconds)), Float(frame.points(diffusionRadius) * cell))
        return [
            Pass.fill(state.deposits, range: 0..<state.deposits.length, value: 0),
            EffectLibrary.pass(
                "trail_agents", textures: [trails.before, food],
                buffers: [.buffer(state.agents), .buffer(state.deposits), .value(sensing), .value(motion), .value(SIMD2(seed, UInt32(truncatingIfNeeded: step.index)))], grid: points),
            EffectLibrary.pass("trail_agents_diffuse", textures: [trails.after, trails.before], buffers: [.buffer(state.deposits), .value(relaxation)])
        ]
    }
}
