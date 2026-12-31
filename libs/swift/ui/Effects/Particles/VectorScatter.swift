public import EffectsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import Vector
internal import VectorLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct VectorScatter: Sendable {
    public var emission: effect_population_emission
    public var marks: effect_population_marks = .init()
    public var density: (any MTLTexture)? = nil
    public var directions: (any MTLTexture)? = nil
    public var outline: (any MTLTexture)? = nil
    public var lines: (any MTLTexture)? = nil

    public func drawn(_ artwork: [VectorNode], on ring: FrameRing) async throws(RenderingError) -> VectorNode {
        let counted = try await plan(making: [.starts, .count], capacity: 0).run(label: "VectorScatter.Count", on: ring)
        let count = try unsafe counted.withRows(of: UInt32.self, for: effect_population_role.count, in: 0..<1) { $0[0] }
        let placed: Pass.Plan.Results? =
            switch count {
            case 0: nil
            default:
                try await plan(making: [.marks], capacity: count, starts: RenderingError.require(counted[effect_population_role.starts], or: .unavailable(.plan))).run(
                    label: "VectorScatter.Marks", on: ring)
            }
        let copies =
            try unsafe placed?.withRows(of: vector_placement.self, for: effect_population_role.marks, in: 0..<Int(count)) { rows in
                rows.indices.compactMap { index in rows[index].tint.w > 0 ? rows[index] : nil }
            } ?? []
        return copies.isEmpty ? VectorNode(.group(VectorGroup(), [])) : VectorNode(.instances(VectorInstances(placements: copies), artwork))
    }

    private func plan(making roles: Set<effect_population_role>, capacity: UInt32, starts: Pass.Plan.Resource? = nil) -> Pass.Plan {
        func picture(_ texture: (any MTLTexture)?) -> Pass.Plan.Resource? { texture.map { texture in .texture(texture) } }
        let reading: [effect_population_role: Pass.Plan.Resource?] = [.starts: starts, .density: picture(density), .directions: picture(directions), .outline: picture(outline), .lines: picture(lines)]
        return Pass.Plan(size: SIMD2(repeating: Int(emission.tiles)), reading: reading, making: roles, library: .bundle(EffectLibrary.bundle)) { [emission, marks] request, storage, size, refusal in
            var population = unsafe effect_population(emission: emission, fields: nil, marks: marks)
            unsafe population.emission.capacity = capacity
            return unsafe effect_population_plan(&population, request, storage, size, refusal)
        }
    }
}
