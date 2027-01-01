internal import Concurrency
public import Containers
public import CoreGraphics
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
internal import SchedulingLayout
public import ShadingLayout
public import SimulationLayout
public import SwiftUI
internal import Vector

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Growth: Editable, Equatable, Sendable {
    @TaggedCodable(tag: "kind") public enum Form: Equatable, Sendable {
        case branches(_ parameters: simulation_branch_parameters = .tree_root)
        case discharge(_ parameters: simulation_discharge_parameters = .lightning)

        fileprivate var shared: (step: Float, most: Int, girth: field_branch_girth, refusals: [RenderingError.Refusal]) {
            switch self {
            case .branches(let asked): (asked.step, Int(asked.most), asked.girth, asked.refusals)
            case .discharge(let asked): (asked.step, Int(asked.most), asked.girth, asked.refusals)
            }
        }
    }

    public struct Trees: Equatable, Sendable {
        public let stations: [field_branch_station]
        public let girth: field_branch_girth

        public var seconds: Double { Double(stations.lazy.map(\.arrival).max() ?? 0) }

        public func stations(at time: Double) -> [field_branch_station] {
            var trimmed = [field_branch_station](repeating: .init(), count: stations.count)
            var rows = trimmed.mutableSpan
            let count = withUnsafePointer(to: girth) { girth in unsafe field_branches_trim(stations.span, Float(time), girth, &rows) }
            trimmed.removeLast(trimmed.count - count)
            return trimmed
        }
    }

    @Init(label: "_") public var form: Form = .branches()
    @Init(label: "from") public var starts: [simulation_growth_tip]
    @Init(label: "toward") public var targets: [SIMD3<Float>] = []
    public var ground: Field? = nil
    public var walls: Field? = nil
    public var opening: Field? = nil
    public var space: SimulationSpace = SimulationSpace()

    @concurrent public func grown(in frame: EffectFrame, over picture: (any MTLTexture)? = nil, using renderer: Renderer) async throws(RenderingError) -> Trees {
        try RenderingError.checkCancellation()
        let (step, most, girth, refusals) = form.shared
        try RenderingError.require(none: refusals)
        try RenderingError.require(count: starts.count, within: 1...most, at: "tips")
        let grid = try space.grid(in: frame)
        let meters = grid.size.x / Float(frame.bounds.width)
        let fertile = ground?.combined(.greatest, with: .value(0x1p-10)) ?? .value(1)
        let fields = [fertile.combined(.product, with: walls?.inverted ?? .value(1)), opening].compactMap(\.self)
        let isBare = ground == nil && walls == nil && opening == nil
        let samples = try await isBare ? [] : numbers(of: fields, on: grid, reaching: grid.size / meters, in: frame, over: picture, using: renderer)
        var domain = grid.domain
        domain.size = packed_float3(SIMD3(grid.size.x, grid.size.y, space.depth > 0 ? grid.size.z : 0.5 * step))
        let tips = starts.lazy.map { start in start.with { tip in tip.position = tip.position.scaled(by: meters) } }
        let places = targets.lazy.map { target in packed_float3(target * meters) }
        let grown = try (samples.first ?? []).withUnsafeBufferPointer { openness throws(RenderingError) in
            try (samples.dropFirst().first ?? []).withUnsafeBufferPointer { opening throws(RenderingError) in
                try RecordArena.with { arena throws(RenderingError) in
                    let scene = unsafe simulation_growth_scene(
                        domain: domain, cells: grid.counts, openness: openness.isEmpty ? nil : openness.baseAddress, opening: opening.isEmpty ? nil : opening.baseAddress, tips: arena.buffer(tips),
                        tip_count: tips.count, targets: arena.buffer(places), target_count: places.count)
                    return try unsafe stations(of: scene, room: most)
                }
            }
        }
        let stations = grown.map { station in
            station.with { station in (station.position, station.radius, station.distance) = (station.position.scaled(by: 1 / meters), station.radius / meters, station.distance / meters) }
        }
        return Trees(stations: stations, girth: girth.with { girth in (girth.tip, girth.widest) = (girth.tip / meters, girth.widest / meters) })
    }

    @unsafe private func stations(of scene: simulation_growth_scene, room: Int) throws(RenderingError) -> [field_branch_station] {
        try RenderingError.checkCancellation()
        return try withUnsafePointer(to: scene) { scene throws(RenderingError) in
            try unsafe [field_branch_station](unsafeUninitializedCapacity: room) { rows, written throws(RenderingError) in
                let count = try unsafe RenderingError.written { refusal in
                    switch form {
                    case .branches(let asked): withUnsafePointer(to: asked) { asked in unsafe simulation_branches_grow(scene, asked, rows.baseAddress, rows.count, refusal) }
                    case .discharge(let asked): withUnsafePointer(to: asked) { asked in unsafe simulation_discharge_grow(scene, asked, rows.baseAddress, rows.count, refusal) }
                    }
                }
                try RenderingError.checkCancellation()
                try RenderingError.require(count <= rows.count, .capacity(count, limit: rows.count))
                written = count
            }
        }
    }

    private func numbers(
        of fields: [Field], on grid: SimulationSpace.Grid, reaching size: SIMD3<Float>, in frame: EffectFrame, over picture: (any MTLTexture)?, using renderer: Renderer
    ) async throws(RenderingError) -> [[Float]] {
        let ring = try renderer.offscreenRing()
        let targets = try fields.map { field throws(RenderingError) in FieldTarget(field, into: try ring.device.texture(.volume(.r32Float, of: grid.cells, storage: .shared), label: "Effects.Growth"))
        }
        let textures = EffectTextures(source: picture, destination: targets[0].texture, session: ComputeEffectSession(ring: ring))
        let ticket = try await ring.submit(label: "Effects.Growth") { graph throws(RenderingError) in
            let content = try textures.content(for: fields, in: frame, into: &graph)
            try graph.write(targets, over: FieldBox(size), showing: content, of: textures, in: frame)
        }
        _ = try await ticket.completion()
        return try targets.map { target throws(RenderingError) in try target.texture.texels(Float.self) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension simulation_growth_tip {
    public init(at place: SIMD3<Float>, heading: SIMD3<Float> = .zero, time: Double = 0) { self.init(position: packed_float3(place), heading: packed_float3(heading), time: Float(time)) }
}

extension packed_float3 { fileprivate func scaled(by factor: Float) -> Self { Self(SIMD3<Float>(self) * factor) } }

extension Path {
    public func places(every spacing: CGFloat, tolerance: CGFloat = 0.25, maximumSteps: Int = 1 << 16) -> [SIMD3<Float>] {
        VectorSegment.places(along: cgPath, every: Float(spacing), tolerance: tolerance, maximumSteps: maximumSteps).map { place in SIMD3(place, 0) }
    }
}
