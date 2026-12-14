internal import Effects
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import simd

// --- [OPERATIONS] ----------------------------------------------------------------------

private func depth(_ surfaces: SharedSurfaces) throws(RenderingError) -> FinishingDepth {
    try FinishingDepth(texture: depthFloatTexture(device: surfaces.device, width: surfaces.width, height: surfaces.height, frame: 0), direction: .forward, clearValue: 1, discontinuity: 0.02)
}

private func hatchLayers(_ count: Int) throws(RenderingError) -> [FinishingHatchLayer] {
    try (0..<count).map { index throws(RenderingError) in
        let order = Float(index)
        return try FinishingHatchLayer(angle: .degrees(30 * Double(index)), spacing: 6 - 0.5 * order, length: 24 - 2 * order, pressure: 0.85, onset: 0.75 - 0.12 * order, softness: 0.12, jitter: 0.15)
    }
}

private func inkPlates() throws(RenderingError) -> [FinishingInkPlate] {
    try [
        FinishingInkPlate(color: SIMD3(0.1, 0.75, 0.9), screen: .round, angle: .degrees(15), spacing: 6),
        FinishingInkPlate(color: SIMD3(0.92, 0.15, 0.55), screen: .ellipse, angle: .degrees(75), spacing: 6),
        FinishingInkPlate(color: SIMD3(0.98, 0.85, 0.12), screen: .diamond, angle: .zero, spacing: 6),
        FinishingInkPlate(color: SIMD3(0.12, 0.12, 0.14), screen: .cross, angle: .degrees(45), spacing: 6)
    ]
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum FinishingSuite {
    internal static func register() {
        registerEffect("edgeAntialias") { _ in FinishingEffect.edgeAntialias(FinishingAntialiasing(threshold: 0.05, searchLength: 24)) }

        [2, 8].forEach { count in
            registerEffect("depthRelight.\(count)") { surfaces throws(RenderingError) in
                let lights = try (0..<count).map { index throws(RenderingError) in
                    let angle = Float(index) * 2 * .pi / Float(count)
                    return try FinishingLight(emitter: .directional(toward: SIMD3(cos(angle), sin(angle), 0.7)), radiance: SIMD3(0.9, 0.85, 0.8), angularRadius: 0.08, shadowDistance: 0.5, rim: 0.2)
                }
                return try FinishingRelight(
                    depth: depth(surfaces), camera: defaultViewportCamera(width: surfaces.width, height: surfaces.height), lights: lights, roughness: 0.4, priorIllumination: 0.35, shadowBias: 0.005)
            }
        }

        registerEffect("cameraMotionBlur") { surfaces throws(RenderingError) in
            try FinishingMotionBlur(
                depth: depth(surfaces), current: defaultViewportCamera(width: surfaces.width, height: surfaces.height),
                previous: defaultViewportCamera(width: surfaces.width, height: surfaces.height, shift: 0.05), shutterAngle: .degrees(180), maximumRadius: 24, taps: 16)
        }

        [UInt16(4), 16].forEach { radius in registerEffect("guidedFilter.\(radius)") { _ throws(RenderingError) in try FinishingGuidedFilter(radius: radius, edgeTolerance: 0.08) } }

        registerEffect("detailPyramid") { _ throws(RenderingError) in try FinishingDetail(gains: [1.3, 1.15, 0.95, 1.05], edgeThreshold: 0.12, shadows: 0.3, highlights: 0.3) }

        registerEffect("dehaze") { _ throws(RenderingError) in
            try FinishingDehaze(
                haze: .darkChannel(radius: 7), air: SIMD3(0.85, 0.88, 0.92), strength: 0.85, minimumTransmission: 0.15, refinement: FinishingGuidedFilter(radius: 8, edgeTolerance: 0.06))
        }

        registerEffect("inkContours") { _ throws(RenderingError) in try FinishingContours(sharpness: 2.5, threshold: 0.08, lineWidth: 1.8, ink: .black, paper: .white) }

        [2, 6].forEach { count in
            registerEffect("imageHatch.\(count)") { _ throws(RenderingError) in try FinishingHatching(layers: hatchLayers(count), fallbackAngle: .degrees(30), ink: .black, paper: .white) }
        }

        registerEffect("spotInk") { _ throws(RenderingError) in try FinishingSpotInk(plates: inkPlates(), paper: SIMD3(0.96, 0.94, 0.9), grain: 0.15) }

        registerEffect("watercolor") { surfaces throws(RenderingError) in
            try FinishingWatercolor(
                paperHeight: scalarR16Texture(device: surfaces.device, width: 256, height: 256, frame: 0), flattenRadius: 6, edgeDarkening: 0.45, bleed: 3, granulation: 0.35, bloom: 0.25)
        }

        registerEffect("stipple", evolves: true) { _ throws(RenderingError) in try FinishingStipple(dotCount: 4_096, radius: 1...4, rounds: 4, ink: .black, paper: .white, seed: 9) }

        registerMetalWorkload("FinishingColorMatch.fit", tags: ["rounds": "8", "lattice": "16", "resolution": "1920x1080"]) { () async throws(RenderingError) in
            let surfaces = try sharedSurfaces(width: 1_920, height: 1_080)
            let session = ComputeEffectSession(device: surfaces.device)
            return WorkloadDescriptor(label: "colorMatch", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                let source = frame == 0 ? surfaces.naturalA : surfaces.naturalB
                try FinishingColorMatch.fit(source: source, reference: frame == 0 ? surfaces.naturalB : surfaces.naturalA, rounds: 8, size: 16, session: session, into: &graph).encode(
                    source: source, destination: surfaces.output, context: .idle, budget: .full, session: session, into: &graph)
            }
        }
    }
}
