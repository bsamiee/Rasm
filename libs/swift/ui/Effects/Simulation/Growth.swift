internal import CoreGraphics
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import SchedulingLayout
public import ShadingLayout
public import SimulationLayout
public import SwiftUI
internal import Vector

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Growth: Editable, Equatable, Sendable {
    public enum Form: Equatable, Sendable {
        case branches(simulation_branch_parameters = .treeRoot)
        case discharge(simulation_discharge_parameters = .lightning)

        fileprivate var shared: (step: Float, most: UInt32, girth: field_branch_girth) {
            switch self {
            case .branches(let asked): (asked.step, asked.most, asked.girth)
            case .discharge(let asked): (asked.step, asked.most, asked.girth)
            }
        }
    }

    public struct Trees: Equatable, Sendable {
        public let stations: [field_branch_station]
        public let girth: field_branch_girth

        public var seconds: Double { Double(stations.lazy.map(\.arrival).max() ?? 0) }

        public func stations(at time: Double) -> [field_branch_station] {
            withUnsafePointer(to: girth) { girth in
                unsafe [field_branch_station](unsafeUninitializedCapacity: stations.count) { rows, count in
                    count = unsafe field_branches_trim(stations, stations.count, Float(time), girth, rows.baseAddress, rows.count)
                }
            }
        }
    }

    @Init(label: "_") public var form: Form = .branches()
    @Init(label: "from") public var starts: [simulation_growth_tip]
    @Init(label: "toward") public var targets: [SIMD3<Float>] = []
    public var ground: Field? = nil
    public var walls: Field? = nil
    public var opening: Field? = nil
    public var space: SimulationSpace = SimulationSpace()

    // --- [GROWING]

    @concurrent public func grown(in frame: EffectFrame, over picture: (any MTLTexture)? = nil, using renderer: Renderer) async throws(RenderingError) -> Trees {
        let grid = try space.grid(in: frame)
        let (step, most, girth) = form.shared
        let meters = grid.size.x / Float(frame.bounds.width)
        let fertile = ground?.combined(.greatest, with: .value(0x1p-10)) ?? .value(1)
        let fields = [fertile.combined(.product, with: walls?.inverted ?? .value(1)), opening ?? .value(0)]
        let isBare = ground == nil && walls == nil && opening == nil
        let numbers = try await isBare ? [[], []] : numbers(of: fields, on: grid, reaching: grid.size / meters, in: frame, over: picture, using: renderer)
        var domain = grid.domain
        domain.size = packed_float3(SIMD3(grid.size.x, grid.size.y, space.depth > 0 ? grid.size.z : 0.5 * step))
        let tips = starts.map { start in start.with { tip in tip.position = tip.position.scaled(by: meters) } }
        let places = targets.map { target in packed_float3(target * meters) }
        let arena = RecordArena()
        defer { withExtendedLifetime(arena) {} }
        let scene = unsafe simulation_growth_scene(
            domain: domain, cells: (UInt32(grid.cells.x), UInt32(grid.cells.y), UInt32(grid.cells.z)), openness: arena.list(numbers[0]), opening: arena.list(numbers[1]), tips: arena.list(tips),
            tip_count: tips.count, targets: arena.list(places), target_count: places.count)
        let stations = try unsafe stations(of: scene, room: Int(most)).map { station in
            station.with { station in
                (station.position, station.radius, station.distance) = (station.position.scaled(by: 1 / meters), station.radius / meters, station.distance / meters)
            }
        }
        return Trees(stations: stations, girth: girth.with { girth in (girth.tip, girth.widest) = (girth.tip / meters, girth.widest / meters) })
    }

    @unsafe private func stations(of scene: simulation_growth_scene, room: Int) throws(RenderingError) -> [field_branch_station] {
        var (count, refusal) = unsafe (0, scheduling_refusal())
        let rows = unsafe withUnsafePointer(to: scene) { scene in
            unsafe [field_branch_station](unsafeUninitializedCapacity: room) { rows, written in
                count =
                    switch form {
                    case .branches(let asked): unsafe withUnsafePointer(to: asked) { asked in unsafe simulation_branches_grow(scene, asked, rows.baseAddress, room, &refusal) }
                    case .discharge(let asked): unsafe withUnsafePointer(to: asked) { asked in unsafe simulation_discharge_grow(scene, asked, rows.baseAddress, room, &refusal) }
                    }
                written = count > room ? 0 : count
            }
        }
        return switch count {
        case 0: throw unsafe RenderingError(refusal)
        case ...room: rows
        default: try unsafe stations(of: scene, room: count)
        }
    }

    private func numbers(
        of fields: [Field], on grid: SimulationSpace.Grid, reaching size: SIMD3<Float>, in frame: EffectFrame, over picture: (any MTLTexture)?, using renderer: Renderer
    ) async throws(RenderingError) -> [[Float]] {
        let ring = renderer.offscreen
        let targets = try fields.map { field throws(RenderingError) in
            FieldTarget(field, into: try ring.device.texture(grid.descriptor(.r32Float, storage: .shared), label: "Effects.Growth"))
        }
        let textures = EffectTextures(source: picture, destination: targets[0].texture, session: ComputeEffectSession(ring: ring))
        let ticket = try await ring.submit(label: "Effects.Growth") { graph throws(RenderingError) in
            let content = try textures.content(for: fields, in: frame, into: &graph)
            let passes = try Pass.fields(targets, over: FieldBox(size), time: frame.context.time, content: content) { made throws(RenderingError) in
                try graph.standing(for: made, in: textures, of: frame)
            }.passes
            try graph.encode(passes)
        }
        _ = try await ticket.completion()
        return targets.map(\.texture.numbers)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension field_branch_girth: NativeRecord {}

extension field_branch_station: NativeRecord {}

extension simulation_branch_parameters: NativeRecord {}

extension simulation_discharge_parameters: NativeRecord {}

extension simulation_growth_tip: NativeRecord {
    public init(at place: SIMD3<Float>, heading: SIMD3<Float> = .zero, time: Double = 0) {
        self.init(position: packed_float3(place), heading: packed_float3(heading), time: Float(time))
    }
}

extension packed_float3 { fileprivate func scaled(by factor: Float) -> Self { Self(x: x * factor, y: y * factor, z: z * factor) } }

extension Path {
    public func places(every spacing: CGFloat) -> [SIMD3<Float>] { VectorSegment.places(along: cgPath, every: Float(spacing)).map { place in SIMD3(place, 0) } }
}

extension MTLTexture {
    fileprivate var numbers: [Float] {
        let (row, count) = (width * MemoryLayout<Float>.stride, width * height * depth)
        return unsafe Array(unsafeUninitializedCapacity: count) { numbers, written in
            unsafe numbers.baseAddress.map { first in
                unsafe getBytes(first, bytesPerRow: row, bytesPerImage: row * height, from: MTLRegionMake3D(0, 0, 0, width, height, depth), mipmapLevel: 0, slice: 0)
            }
            written = count
        }
    }
}
