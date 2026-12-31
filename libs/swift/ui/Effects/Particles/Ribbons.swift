internal import Color
internal import EffectsLayout
internal import Encoding
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import ParametersLayout
public import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import Vector
internal import VectorLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Ribbons: SurfaceEffect, ComputeEffect, Simulated {
    @TaggedCodable(tag: "kind") public enum Flow: Equatable, Sendable {
        case swirls(across: Double)
        case field(_ along: Field)
        case volume(_ along: Field, corner: SIMD3<Float>, size: SIMD3<Float>, seen: Camera)
    }

    @TaggedCodable(tag: "kind") public enum Width: Equatable, Sendable {
        case length(_ length: EffectLength)
        case inBox(_ width: Double)
    }

    private struct Box {
        var corner = SIMD3<Float>.zero
        let size: SIMD3<Float>
        var camera: Camera? = nil
        var field: Field? = nil
        var swirls = 1.0

        var side: Float { min(size.x, size.y) }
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

    public var drivers: EffectDriver { EffectDriver([box().field?.drivers, starts?.drivers].compactMap(\.self)).union(.clock) }
    public var authoredColors: [EffectColor] {
        let inputs = (box().field?.authoredColors ?? []) + (starts?.authoredColors ?? [])
        return [root, tip] + (colors?.authoredColors ?? []) + inputs
    }

    private func box(over extent: SIMD2<Float> = .one) -> Box {
        let flat = SIMD3(extent / max(extent.min(), .leastNormalMagnitude), 0)
        return switch flow {
        case .swirls(let across): Box(size: flat, swirls: across)
        case .field(let field): Box(size: flat, field: field)
        case .volume(let field, let corner, let size, let camera): Box(corner: corner, size: size, camera: camera, field: field)
        }
    }

    private static func head(after steps: Int, keeping stations: Int) -> SIMD4<UInt32> {
        SIMD4(UInt32(steps % stations), UInt32(steps == 0 ? 0 : min(steps, stations - 1) + 1), UInt32(truncatingIfNeeded: steps), 0)
    }

    // --- [DRAWING]

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let box = box(over: frame.bounds.size.extent)
        let bytes = graph.commandQueue.device.maxBufferLength
        let stationLimit = min(Int(UInt32.max), bytes / max(MemoryLayout<effect_ribbon_station>.stride, MemoryLayout<vector_joint>.stride))
        let rowLimit = bytes / max(MemoryLayout<vector_ribbon>.stride, MemoryLayout<vector_ribbon_path>.stride)
        let lasts: Bool = life.map { life in life.lowerBound > 0 } ?? true
        try RenderingError.require(stations > 1 && count > 0 && box.side > 0 && box.size.z >= 0 && lasts, .parameters)
        let limit = min(stationLimit / stations, rowLimit)
        try RenderingError.require(count <= limit, .capacity(count, limit: limit))
        let stops = colors?.stops.count ?? 0
        let knotLimit = min(Int(UInt32.max), bytes / MemoryLayout<field_knot>.stride)
        try RenderingError.require(stops <= knotLimit, .capacity(stops, limit: knotLimit))
        let space = frame.context.working(for: textures.destination)
        try textures.lit(in: space.displayEncoding, of: frame, label: "Effects.Ribbons", into: &graph) { light, picture, graph throws(RenderingError) in
            let flight = try flown(through: box, of: textures, in: frame, into: &graph)
            let strands = try drawn(flight.state, at: flight.last, share: Float(flight.share), through: box, into: picture, over: light != nil, as: space, in: frame, graph: &graph)
            let under = try light.map { light throws(RenderingError) in try ImagePresentation.copy(light, into: picture) } ?? []
            try graph.encode(under + strands)
        }
    }

    private func drawn(
        _ history: any MTLBuffer, at last: SimulationStep, share: Float, through box: Box, into picture: any MTLTexture, over isLit: Bool, as space: PixelColorSpace, in frame: EffectFrame,
        graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        let extent = SIMD2(Float(picture.width), Float(picture.height))
        let (inBox, across): (Bool, Double) =
            switch width {
            case .length(let length): (false, frame.points(length) / Double(frame.pixelSpan))
            case .inBox(let length): (true, length)
            }
        let knots = (colors?.knots(in: frame.context) ?? []).map { knot in
            let light = SIMD3<Float>(Gamut.sRGB.convert(SIMD3(Double(knot.value.x), Double(knot.value.y), Double(knot.value.z)), to: space.gamut))
            return field_knot(at: knot.at, value: SIMD4(light, knot.value.w))
        }
        let look = effect_ribbon_look(
            speeds: colors?.scale ?? shading_value_scale(), blend: colors?.blend ?? .linear, knots: UInt32(knots.count), root: frame.context.straight(root, in: space),
            tip: frame.context.straight(tip, in: space), stations: UInt32(stations), taper: Float(taper), fading: Float(fading), share: share
        ).held
        let view: vector_ribbon_view
        switch box.camera {
        case let camera?:
            let (placement, clip) = (try camera.flatView(of: picture), try camera.matrix.columns)
            view = vector_ribbon_view(transform: packed_float4x4(rows: clip), extent: extent, scale: extent.y / placement.camera.lens.size.y, nearest: 0x1p-20, moving: 1)
        case nil: view = vector_ribbon_view(over: extent, scale: extent.min())
        }
        let joints = try graph.buffer(of: vector_joint.self, count: count * stations, label: "Effects.Ribbons.Joints")
        let lengths = try graph.buffer(of: Float.self, count: count * stations, label: "Effects.Ribbons.Lengths")
        let paths = try graph.buffer(of: vector_ribbon_path.self, count: count, label: "Effects.Ribbons.Paths")
        let ribbons = try graph.buffer(of: vector_ribbon.self, count: count, label: "Effects.Ribbons.Histories")
        let head = Self.head(after: last.index, keeping: stations)
        let histories = MTLSize(width: count, height: 1, depth: 1)
        let buffers: [Pass.Argument] = [
            .buffer(history), .value(head), .value(look), .array(knots.isEmpty ? [field_knot()] : knots, accesses: []), .buffer(joints), .buffer(lengths), .buffer(paths), .buffer(ribbons)
        ]
        let joined = EffectLibrary.pass("effect_ribbons_join", buffers: buffers, grid: .cooperative(histories, simdgroups: 1))
        let pen = VectorStrokeStyle(start: .butt, end: .butt, space: inBox ? .user : .pixels)
        let rows = VectorRibbons.Joined(paths: .buffer(paths), joints: .buffer(joints), distances: .buffer(lengths))
        let slice = VectorRibbons.Slice(ribbons: .buffer(ribbons), grid: .threadgroups(histories), measured: { _ in (max(Int(head.y) - 1, 0), 0, nil) })
        let drawing = VectorRibbons(strokes: [.init(width: Float(across), style: pen, softness: Float(softness))], paints: [.one], joined: rows, view: view, colored: true, blend: blend)
        let ink = try drawing.pass([slice], into: picture, load: isLit ? .load : .clear, label: "Effects.Ribbons", graph: &graph)
        return [joined, ink]
    }

    // --- [STEPS]

    private func flown(through box: Box, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Evolved<any MTLBuffer> {
        let content = try textures.content(for: [box.field] + (starts?.followed ?? []), in: frame, into: &graph)
        let spacing = (Double(box.size.x) * Double(box.size.y) / Double(count)).squareRoot() / Double(box.side)
        let placed = starts ?? Scatter(spacing: spacing, size: Varying(spacing / 2), density: 1, seed: seed)
        return try textures.session.evolve(
            Self.self, for: .init(count, stations, seed, box.corner, box.size), clock: clock, to: frame.context.time, into: &graph,
            make: { allocator throws(RenderingError) in try allocator.buffer(of: effect_ribbon_station.self, count: count * stations, label: "Effects.Ribbons") },
            step: { history, step, graph throws(RenderingError) in
                switch step.index {
                case 0: return []
                default:
                    let flow = try box.field.map { field throws(RenderingError) in
                        let counts = (box.size / box.side * Float(max(cells, 1))).rounded(.toNearestOrAwayFromZero)
                        let limit = imaging_pixel_block.maximumTextureWidth(on: history.device, type: .type3D)
                        try RenderingError.require(all(counts .>= 0) && all(counts .<= Float(limit)), .capacity(Int(exactly: counts.max()) ?? Int.max, limit: limit))
                        let sides = pointwiseMax(SIMD3<Int>(counts), .one)
                        let flow = try graph.texture(.volume(.rgba16Float, of: sides), label: "Effects.Ribbons.Flow")
                        let place = box.camera == nil ? FieldBox(SIMD3(frame.bounds.size.extent, 0)) : FieldBox(box.size, at: box.corner)
                        try graph.write([FieldTarget(field, into: flow)], over: place, at: step, showing: content, of: textures, in: frame)
                        return flow
                    }
                    let births = try Optional(placed).arguments(at: frame.context.looped(step).time, over: frame.bounds.size.extent, reading: content, stream: "ribbons", on: history.device) {
                        made throws(RenderingError) in try graph.standing(for: made, in: textures, of: frame.at(step.time))
                    }
                    let flight = effect_ribbon_flight(
                        corner: packed_float3(box.corner), size: packed_float3(box.size), ending: life.map { life in SIMD2(Float(1 / life.upperBound), Float(1 / life.lowerBound)) } ?? .zero,
                        swirls: Float(box.swirls), speed: Float(pace), interval: Float(step.seconds), stations: UInt32(stations), count: UInt32(count), seed: seed
                    ).held
                    let buffers: [Pass.Argument] = [.buffer(history), .value(Self.head(after: step.index - 1, keeping: stations)), .value(flight)] + births
                    let points = Pass.Grid.threads(MTLSize(width: count, height: 1, depth: 1))
                    return [EffectLibrary.pass("effect_ribbons_step", textures: [flow], buffers: buffers, constants: [0: .bool(box.camera != nil)], grid: points)]
                }
            })
    }
}
