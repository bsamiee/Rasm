internal import Effects
@unsafe @preconcurrency internal import Metal
internal import Rendering

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerWarping() {
    [4, 16].forEach { strokeCount in
        registerMetalWorkload("FieldSimulation.liquify", tags: ["strokes": "\(strokeCount)"]) { resolution async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution)
            let session = ComputeEffectSession(device: surfaces.device)
            let side = Float(min(resolution.width, resolution.height))
            let strokes = (0..<strokeCount).map { index in
                let along = Float(index + 1) / Float(strokeCount + 1)
                return LiquifyStroke(
                    center: SIMD2(along * Float(resolution.width), (1 - along) * Float(resolution.height)), radius: side / 9, translation: SIMD2(0.017, -0.011) * side, radialStrength: 0.25,
                    rotation: 0.2)
            }
            return Workload(from: surfaces.natural, into: surfaces.output, answer: changes(light: 0.7...1.4, detail: 0.5...1.6, touched: 0.02...0.8, balance: 0.4...1.6)) {
                source, _, graph throws(RenderingError) in try FieldSimulation.liquify(strokes, source: source, destination: surfaces.output, session: session, into: &graph)
            }
        }
    }
}
