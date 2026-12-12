public import Encoding
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public enum FieldImageEffect: ComputeEffect {
    case signedDistance(alphaThreshold: Float = 0.5)
    case radiance(baseInterval: Float = 4, probeSpacing: Int = 2, maximumLevels: Int = 6)

    // --- [ENCODING]

    public func encode(source: any MTLTexture, destination: any MTLTexture, context _: EffectContext, budget _: EffectBudget, into graph: inout PassGraph) throws(DomainError<MetalPipelineReason>) {
        let allocator = ComputeEffectSession(device: graph.commandQueue.device)
        _ =
            switch self {
            case .signedDistance(let threshold) where threshold.isFinite: try distance(threshold: min(max(0, threshold), 1), mask: source, output: destination, allocator: allocator, into: &graph)
            case .radiance(let interval, let spacing, let count) where interval.isFinite && interval > 0 && spacing > 0 && count > 0:
                try radiance(interval: interval, spacing: spacing, levelLimit: count, scene: source, output: destination, allocator: allocator, into: &graph)
            case .signedDistance, .radiance: throw .init(subject: "FieldImageEffect", reason: .invalidPassUsage("Invalid field parameters"))
            }
    }

    // --- [DISTANCE]

    private func distance(threshold: Float, mask: any MTLTexture, output: any MTLTexture, allocator: ComputeEffectSession, into graph: inout PassGraph) throws(DomainError<MetalPipelineReason>) {
        try output.validateField(inputs: [mask], device: allocator.device, formats: [.r16Float, .r32Float, .rg16Float, .rg32Float, .rgba16Float, .rgba32Float])
        let labels = try (0..<2).map { index throws(DomainError<MetalPipelineReason>) in
            try allocator.makeTexture(width: mask.width, height: mask.height, pixelFormat: .rgba32Float, label: "Distance.Labels.\(index)")
        }
        let alpha = try graph.scratch.allocate(threshold).gpuAddress
        let seed = ProceduralDispatch("field_jump_flood_seed", output: labels[0], inputs: [mask], buffers: [.address(alpha)])
        let extent = max(mask.width, mask.height)
        let exponent = max(0, Int.bitWidth - (extent - 1).leadingZeroBitCount - 1)
        let jumps = stride(from: exponent, through: 0, by: -1).map { 1 << $0 } + [1]
        let flood = try jumps.enumerated().map { index, step throws(DomainError<MetalPipelineReason>) in
            let strideAddress = try graph.scratch.allocate(Int32(step)).gpuAddress
            return ProceduralDispatch("field_jump_flood", output: labels[(index + 1) % 2], inputs: [labels[index % 2]], buffers: [.address(strideAddress)])
        }
        let resolve = ProceduralDispatch("field_jump_flood_resolve", output: output, inputs: [labels[jumps.count % 2]])
        try ProceduralDispatch.encode([seed] + flood + [resolve], into: &graph)
    }

    // --- [RADIANCE]

    private func radiance(
        interval: Float, spacing: Int, levelLimit: Int, scene: any MTLTexture, output: any MTLTexture, allocator: ComputeEffectSession, into graph: inout PassGraph
    ) throws(DomainError<MetalPipelineReason>) {
        try output.validateField(inputs: [scene], device: allocator.device, matchingSize: false)
        let baseProbes = SIMD2((scene.width - 1) / spacing + 1, (scene.height - 1) / spacing + 1)
        let atlasLevels = Int.bitWidth - min(baseProbes.x, baseProbes.y).leadingZeroBitCount
        let diagonalSquared = Float(scene.width * scene.width + scene.height * scene.height)
        let coverageLevels = sequence(first: interval) { $0 * 4 }.prefix(max(0, min(atlasLevels, levelLimit) - 1)).prefix(while: { $0 * $0 < diagonalSquared }).count + 1
        let ranks = (0..<coverageLevels).reversed()
        let baseInterval = try graph.scratch.allocate(interval).gpuAddress
        let cascades = try ranks.map { level throws(DomainError<MetalPipelineReason>) in
            let side = 2 << level
            let extent = SIMD2(side * max(1, baseProbes.x >> level), side * max(1, baseProbes.y >> level))
            let local = try allocator.makeTexture(width: extent.x, height: extent.y, pixelFormat: .rgba16Float, label: "Radiance.\(level).Local")
            let merged = level == ranks.first ? local : try allocator.makeTexture(width: extent.x, height: extent.y, pixelFormat: .rgba16Float, label: "Radiance.\(level).Merged")
            let levelAddress = try graph.scratch.allocate(UInt32(level)).gpuAddress
            return (local: local, merged: merged, level: BufferBinding.address(levelAddress))
        }
        let passes = cascades.enumerated().flatMap { index, cascade in
            let trace = ProceduralDispatch("field_radiance_trace", output: cascade.local, inputs: [scene], buffers: [cascade.level, .address(baseInterval)])
            return index == 0 ? [trace] : [trace, ProceduralDispatch("field_radiance_merge", output: cascade.merged, inputs: [cascade.local, cascades[index - 1].merged], buffers: [cascade.level])]
        }
        let base = cascades[coverageLevels - 1].merged
        try ProceduralDispatch.encode(passes + [ProceduralDispatch("field_radiance_resolve", output: output, inputs: [base])], into: &graph)
    }
}
