internal import Color
internal import CoreGraphics
internal import EffectsLayout
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Ribbons: SurfaceEffect, ComputeEffect {
    public enum Flow: Equatable, Sendable {
        case swirls(across: Double)
        case field(Field)
        case volume(Field, corner: SIMD3<Float>, size: SIMD3<Float>, seen: Camera)
    }

    public enum Width: Equatable, Sendable {
        case length(EffectLength)
        case inBox(Double)
    }

    private struct Box {
        let corner: SIMD3<Float>
        let size: SIMD3<Float>
        let camera: Camera?
        let field: Field?
        let swirls: Double

        var side: Float { min(size.x, size.y) }

        init(_ flow: Flow, over extent: SIMD2<Float>) {
            let flat = SIMD3(extent / max(extent.min(), .leastNormalMagnitude), 0)
            let laid: (corner: SIMD3<Float>, size: SIMD3<Float>, camera: Camera?, field: Field?, swirls: Double) =
                switch flow {
                case .swirls(let across): (.zero, flat, nil, nil, across)
                case .field(let field): (.zero, flat, nil, field, 1)
                case .volume(let field, let corner, let size, let camera): (corner, size, camera, field, 1)
                }
            (corner, size, camera, field, swirls) = laid
        }
    }

    @Init(label: "along") public var flow: Flow
    public var count: Int = 512
    public var stations: Int = 32
    public var width: Width = .length(3)
    public var root: EffectColor = .white
    public var tip: EffectColor = .white.opacity(0.1)
    public var colors: ColorScale? = nil
    public var taper: Double = 1
    public var softness: Double = 0.35
    public var life: ClosedRange<Double>? = nil
    public var fading: Double = 0
    public var pace: Double = 1
    public var starts: Scatter? = nil
    public var blend: PipelineBlendMode = .additive
    public var cells: Int = 256
    public var clock: SimulationClock = .init()
    public var seed: UInt32 = 0

    private var field: Field? {
        switch flow {
        case .swirls: nil
        case .field(let field), .volume(let field, _, _, _): field
        }
    }

    public var drivers: EffectDriver { EffectDriver([field?.drivers, starts?.drivers].compactMap(\.self)).union(.clock) }
    public var authoredColors: [EffectColor] { [root, tip] + (colors?.authoredColors ?? []) }

    public func passes(context _: EffectContext, budget _: EffectBudget) -> [EffectPass] { [.drawn(by: self)] }

    // --- [DRAWING]

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (target, device) = (textures.destination, graph.commandQueue.device)
        let box = Box(flow, over: frame.bounds.size.extent)
        let limit = min(Int(UInt32.max), device.maxBufferLength / MemoryLayout<effect_ribbon_station>.stride)
        try RenderingError.require(stations > 1 && count > 0 && box.side > 0 && box.size.z >= 0 && box.swirls > 0 && (life.map { life in life.lowerBound > 0 } ?? true), .parameters)
        try RenderingError.require(count <= limit / stations, .capacity(count, limit: limit / stations))
        let space = frame.context.working(for: target)
        let light = try textures.source.map { _ throws(RenderingError) in try textures.working(in: space.displayEncoding, of: frame, into: &graph).picture }
        let picture = try graph.effectTexture(like: target, format: .rgba16Float, label: "Effects.Ribbons", usage: [.shaderRead, .shaderWrite, .renderTarget])
        let (history, last, share) = try flown(through: box, of: textures, in: frame, into: &graph)
        let strands = try drawn(history, at: last, share: Float(share), through: box, into: picture, over: light != nil, as: space, in: frame)
        let under = try light.map { light throws(RenderingError) in try ImagePresentation.copy(light, into: picture) } ?? []
        try graph.encode(under + [strands])
        try textures.present(picture, as: metal_pixel_encoding(encoding: space.displayEncoding, alpha: .premultiplied), in: frame, into: &graph)
    }

    private static func head(after steps: Int, keeping stations: Int) -> SIMD4<UInt32> {
        SIMD4(UInt32(steps % stations), UInt32(steps == 0 ? 0 : min(stations, steps + 1)), UInt32(truncatingIfNeeded: steps), 0)
    }

    private func drawn(
        _ history: any MTLBuffer, at last: SimulationStep, share: Float, through box: Box, into picture: any MTLTexture, over isLit: Bool, as space: PixelColorSpace, in frame: EffectFrame
    ) throws(RenderingError) -> Pass {
        let request = RenderRequest(
            .mesh("effect_ribbons_mesh"), fragment: "effect_ribbons_ink", attachments: [.init(picture.pixelFormat, blend: blend)], geometryConstants: [0: .bool(box.camera != nil)])
        let pipeline = try EffectLibrary.pipelineLibrary(on: picture.device).prepared(request)
        let extent = SIMD2(Float(picture.width), Float(picture.height))
        let (inBox, across): (Bool, Double) =
            switch width {
            case .length(let length): (false, frame.points(length) / Double(frame.context.pixelLength))
            case .inBox(let length): (true, length)
            }
        let knots = (colors?.knots(in: frame.context) ?? []).map { knot in
            let light = SIMD3<Float>(Gamut.sRGB.convert(SIMD3(Double(knot.value.x), Double(knot.value.y), Double(knot.value.z)), to: space.gamut))
            return field_knot(at: knot.at, value: SIMD4(light, knot.value.w))
        }
        let look = effect_ribbon_look(
            speeds: colors?.scale ?? value_scale(), blend: colors?.blend ?? .linear, knots: UInt32(knots.count), root: frame.context.straight(root, in: space), tip: frame.context.straight(tip, in: space),
            extent: extent, scale: extent.min(), width: Float(across / 2), taper: Float(taper), softness: Float(softness), fading: Float(max(0, fading)), share: share, in_box: inBox ? 1 : 0)
        let view = try box.camera.map { camera throws(RenderingError) in Pass.Argument.value(try camera.flatView(of: picture)) }
        let pieces = 1 + (stations - 2) / Int(effect_ribbon_segments)
        let (total, most) = (pieces * count, pipeline.maxTotalThreadgroupsPerMeshGrid)
        let batches = stride(from: 0, to: total, by: most).map { first in
            let grid = SIMD3(UInt32(stations), UInt32(pieces), UInt32(first))
            let buffers: [Pass.Argument?] = [
                .buffer(history), .value(Self.head(after: last.index, keeping: stations)), .value(grid), .value(look), view, .array(knots.isEmpty ? [field_knot()] : knots, accesses: [])
            ]
            return Pass.RenderCommand.mesh(
                .compiled(pipeline), .threadgroups(MTLSize(width: min(most, total - first), height: 1, depth: 1)), meshThreads: MTLSize(width: Int(effect_ribbon_lanes), height: 1, depth: 1),
                meshBindings: Pass.bindings(buffers: buffers))
        }
        return Pass.render(into: picture, load: isLit ? .load : .clear, label: "Effects.Ribbons") { batches }
    }

    // --- [STEPS]

    private func flown(
        through box: Box, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph
    ) throws(RenderingError) -> (history: any MTLBuffer, last: SimulationStep, share: Double) {
        let content = try textures.content(for: [box.field], in: frame, into: &graph)
        let light = try textures.content(for: starts?.followed ?? [], in: frame, into: &graph)
        let spacing = (Double(box.size.x) * Double(box.size.y) / Double(count)).squareRoot() / Double(box.side)
        let placed = starts ?? Scatter(spacing: spacing, size: Varying(spacing / 2), density: 1, seed: seed)
        return try textures.session.evolve(
            Self.self, for: (count, stations, seed, box.corner, box.size), clock: clock, to: frame.context.time, into: &graph,
            make: { allocator throws(RenderingError) in try allocator.buffer(of: effect_ribbon_station.self, count: count * stations, label: "Effects.Ribbons") },
            step: { history, step, graph throws(RenderingError) in
                switch step.index {
                case 0: ()
                default:
                    let flow = try velocity(through: box, at: step, showing: content, of: textures, in: frame, into: &graph)
                    let births = try Optional(placed).arguments(at: frame.context.looped(step).time, over: frame.bounds.size.extent, reading: light, stream: "ribbons", on: history.device) { made throws(RenderingError) in
                        try graph.standing(for: made, in: textures, of: frame.at(step.time))
                    }
                    let flight = effect_ribbon_flight(
                        corner: packed_float3(box.corner), size: packed_float3(box.size), ending: life.map { life in SIMD2(Float(1 / life.upperBound), Float(1 / life.lowerBound)) } ?? .zero,
                        swirls: Float(box.swirls), speed: Float(pace), interval: Float(step.seconds), stations: UInt32(stations), count: UInt32(count), seed: seed)
                    let advance = EffectLibrary.pass(
                        "effect_ribbons_step", textures: [flow], buffers: [.buffer(history), .value(Self.head(after: step.index - 1, keeping: stations)), .value(flight)] + births,
                        constants: [0: .bool(box.camera != nil)], grid: .threads(MTLSize(width: count, height: 1, depth: 1)))
                    try EffectLibrary.encode([advance], into: &graph, label: "Effects.Ribbons")
                }
            })
    }

    private func velocity(
        through box: Box, at step: SimulationStep, showing content: FieldPicture?, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph
    ) throws(RenderingError) -> (any MTLTexture)? {
        try box.field.map { field throws(RenderingError) in
            let sides = pointwiseMax(SIMD3<Int>(box.size / box.side * Float(max(cells, 1)), rounding: .toNearestOrAwayFromZero), .one)
            let descriptor = MTLTextureDescriptor()
            (descriptor.textureType, descriptor.pixelFormat) = (.type3D, .rgba16Float)
            (descriptor.width, descriptor.height, descriptor.depth) = (sides.x, sides.y, sides.z)
            (descriptor.usage, descriptor.storageMode) = ([.shaderRead, .shaderWrite], .private)
            let flow = try graph.texture(descriptor, label: "Effects.Ribbons.Flow")
            let place = box.camera == nil ? FieldBox(SIMD3(frame.bounds.size.extent, 0)) : FieldBox(box.size, at: box.corner)
            let passes = try Pass.fields([FieldTarget(field, into: flow)], over: place, time: frame.context.looped(step).time, shutter: step.seconds, content: content) { made throws(RenderingError) in
                try graph.standing(for: made, in: textures, of: frame.at(step.time))
            }.passes
            try graph.encode(passes)
            return flow
        }
    }
}
