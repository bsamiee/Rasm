@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public enum FieldImageEffect: ComputeEffect {
    case signedDistance(alphaThreshold: Float = 0.5)
    case radiance(baseInterval: Float = 4, probeSpacing: Int = 2, maximumLevels: Int = 6)

    // --- [ENCODING]

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context _: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        switch self {
        case .signedDistance(let threshold) where threshold.isFinite: try distance(threshold: min(max(0, threshold), 1), mask: source, output: destination, session: session, into: &graph)
        case .radiance(let interval, let spacing, let count) where interval.isFinite && interval > 0 && spacing > 0 && count > 0:
            try radiance(interval: interval, spacing: spacing, levelLimit: count, scene: source, output: destination, session: session, into: &graph)
        case .signedDistance, .radiance: throw .init(.unmet(.parameters))
        }
    }

    // --- [DISTANCE]

    private func distance(threshold: Float, mask: any MTLTexture, output: any MTLTexture, session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError) {
        try output.validateField(inputs: [mask], device: session.device, formats: [.r16Float, .r32Float, .rg16Float, .rg32Float, .rgba16Float, .rgba32Float])
        let (seedTarget, flood, field) = try EffectLibrary.jumpFlood(width: mask.width, height: mask.height, session: session, in: graph)
        let seed = EffectLibrary.pass("field_jump_flood_seed", textures: [seedTarget, mask], buffers: [.value(threshold), .value(mask.pixelFormat.defaultCoverageChannel.rawValue)])
        let resolve = EffectLibrary.pass("field_jump_flood_resolve", textures: [output, field])
        try EffectLibrary.encode([seed] + flood + [resolve], into: &graph)
    }

    // --- [RADIANCE]

    private func radiance(
        interval: Float, spacing: Int, levelLimit: Int, scene: any MTLTexture, output: any MTLTexture, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        try output.validateField(inputs: [scene], device: session.device, matchingSize: false)
        let baseProbes = SIMD2((scene.width - 1) / spacing + 1, (scene.height - 1) / spacing + 1)
        let atlasLevels = Int.bitWidth - min(baseProbes.x, baseProbes.y).leadingZeroBitCount
        let diagonalSquared = Float(scene.width * scene.width + scene.height * scene.height)
        let reaches = sequence(first: interval) { reach in reach * 4 }.prefix(max(0, min(atlasLevels, levelLimit) - 1))
        let coverageLevels = reaches.prefix { reach in reach * reach < diagonalSquared }.count + 1
        let cascades = try session.resources(of: Self.self, for: (baseProbes, coverageLevels), in: graph) { () throws(RenderingError) in
            try (0..<coverageLevels).reversed().map { level throws(RenderingError) in
                let side = 2 << level
                let extent = SIMD2(side * max(1, baseProbes.x >> level), side * max(1, baseProbes.y >> level))
                return (level: UInt32(level), atlas: try session.makeTexture(width: extent.x, height: extent.y, pixelFormat: .rgba16Float, label: "Radiance.\(level)"))
            }
        }
        let passes = cascades.indices.map { index in
            let upper = cascades[..<index].last?.atlas
            return EffectLibrary.pass(
                "field_radiance_trace", textures: [cascades[index].atlas, scene, upper], buffers: [.value(cascades[index].level), .value(interval)], constants: [0: .bool(upper != nil)])
        }
        try EffectLibrary.encode(passes + [EffectLibrary.pass("field_radiance_resolve", textures: [output, cascades[coverageLevels - 1].atlas])], into: &graph)
    }
}
