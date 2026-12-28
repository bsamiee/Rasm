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
        let count = counted?[effect_population_role.count]?.buffer?.rows(of: UInt32.self).first ?? 0
        let starts = counted?[effect_population_role.starts]
        let placed = try await count > 0 ? plan(making: [.marks], capacity: count, starts: starts).run(label: "VectorScatter.Marks", on: ring) : nil
        let rows = placed?[effect_population_role.marks]?.buffer?.rows(of: vector_placement.self) ?? []
        let copies = rows.prefix(Int(count)).filter { $0.tint.w > 0 }
        return copies.isEmpty ? VectorNode(.group(VectorGroup(), [])) : VectorNode(.instances(VectorInstances(placements: copies), artwork))
    }

    private func plan(making roles: Set<effect_population_role>, capacity: UInt32, starts: Pass.Plan.Resource? = nil) -> Pass.Plan {
        let reading: [effect_population_role: Pass.Plan.Resource?] = [
            .starts: starts, .density: density.map { .texture($0) }, .directions: directions.map { .texture($0) },
            .outline: outline.map { .texture($0) }, .lines: lines.map { .texture($0) },
        ]
        return Pass.Plan(size: SIMD2(repeating: Int(emission.tiles)), reading: reading, making: roles, library: .bundle(EffectLibrary.bundle)) {
            [emission, marks] request, storage, size, refusal in
            var population = unsafe effect_population(emission: emission, fields: nil, marks: marks)
            unsafe population.emission.capacity = capacity
            return unsafe effect_population_plan(&population, request, storage, size, refusal)
        }
    }
}
