internal import Benchmark
internal import BenchmarkSupport
internal import CoreGraphics
internal import Effects
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import SwiftUI
internal import simd

// --- [CONSTANTS] -----------------------------------------------------------------------

private struct ImageTransitionRow: Sendable {
    let label: String
    let scaleTag: String
    let transition: ImageTransition
}

private let imageTransitionRows: [ImageTransitionRow] = [
    ImageTransitionRow(label: "linearCrossfade", scaleTag: "default", transition: .linearCrossfade(highlightWeight: 0.3)),
    ImageTransitionRow(label: "mapWipe", scaleTag: "noise", transition: .mapWipe(.noise(), softness: 0.08)),
    ImageTransitionRow(
        label: "containerMorph", scaleTag: "default", transition: .containerMorph(from: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.4), to: CGRect(x: 0.35, y: 0.35, width: 0.55, height: 0.55))),
    ImageTransitionRow(label: "displaceCrossfade", scaleTag: "s24", transition: .displaceCrossfade(.noise(), strength: 24)),
    ImageTransitionRow(label: "crossZoom", scaleTag: "t8", transition: .crossZoom(taps: 8)), ImageTransitionRow(label: "crossZoom", scaleTag: "t32", transition: .crossZoom(taps: 32)),
    ImageTransitionRow(label: "whipPan", scaleTag: "t8", transition: .whipPan(taps: 8)), ImageTransitionRow(label: "whipPan", scaleTag: "t32", transition: .whipPan(taps: 32)),
    ImageTransitionRow(label: "pageCurl", scaleTag: "r28", transition: .pageCurl(radius: 28)), ImageTransitionRow(label: "tileFlip", scaleTag: "c8", transition: .tileFlip(columns: 8)),
    ImageTransitionRow(label: "tileFlip", scaleTag: "c24", transition: .tileFlip(columns: 24)), ImageTransitionRow(label: "panelFold", scaleTag: "f6", transition: .panelFold(folds: 6))
]

// --- [COMPOSITION] ---------------------------------------------------------------------

internal enum TransitionsSuite {
    internal static func register() {
        imageTransitionRows.forEach { row in
            BenchScales.mediumResolutions.forEach { width, height in
                let resolution = "\(width)x\(height)"
                registerMetalWorkload("ImageTransition.encode", tags: ["transition": row.label, "scale": row.scaleTag, "resolution": resolution]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(width: width, height: height)
                    return WorkloadDescriptor(label: "Transition.\(row.label)", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                        try row.transition.encode(from: surfaces.naturalA, progress: frame == 0 ? 0.35 : 0.65, into: surfaces.output, graph: &graph, to: surfaces.naturalB)
                    }
                }
            }
        }

        BenchScales.mediumResolutions.forEach { width, height in
            let resolution = "\(width)x\(height)"

            [CGFloat(16), CGFloat(40)].forEach { radius in
                registerMetalWorkload("RenderedImageTransition.bokehDissolve", tags: ["radius": "\(Int(radius))", "resolution": resolution]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(width: width, height: height)
                    let transition = RenderedImageTransition.bokehDissolve(radius: radius)
                    return WorkloadDescriptor(label: "Transition.bokehDissolve", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                        try transition.encode(from: surfaces.naturalA, progress: frame == 0 ? 0.35 : 0.65, into: surfaces.output, graph: &graph, to: surfaces.naturalB)
                    }
                }
            }

            registerMetalWorkload("RenderedImageTransition.flowMorph", tags: ["resolution": resolution]) { () async throws(RenderingError) in
                let surfaces = try sharedSurfaces(width: width, height: height)
                let fwd = try motionTexture(device: surfaces.device, width: width, height: height, frame: 0)
                let bwd = try motionTexture(device: surfaces.device, width: width, height: height, frame: 1)
                let conf = try scalarR16Texture(device: surfaces.device, width: width, height: height, frame: 0)
                let transition = RenderedImageTransition.flowMorph(forward: fwd, backward: bwd, confidence: conf)
                return WorkloadDescriptor(label: "Transition.flowMorph", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [fwd, bwd, conf]) {
                    frame, graph throws(RenderingError) in
                    try transition.encode(from: surfaces.naturalA, progress: frame == 0 ? 0.35 : 0.65, into: surfaces.output, graph: &graph, to: surfaces.naturalB)
                }
            }

            [8, 32].forEach { steps in
                registerMetalWorkload("RenderedImageTransition.depthPush", tags: ["steps": "\(steps)", "resolution": resolution]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(width: width, height: height)
                    let depthA = try depthFloatTexture(device: surfaces.device, width: width, height: height, frame: 0)
                    let depthB = try depthFloatTexture(device: surfaces.device, width: width, height: height, frame: 1)
                    let transition = RenderedImageTransition.depthPush(from: depthA, to: depthB, steps: steps)
                    return WorkloadDescriptor(label: "Transition.depthPush", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations + [depthA, depthB]) {
                        frame, graph throws(RenderingError) in
                        try transition.encode(from: surfaces.naturalA, progress: frame == 0 ? 0.35 : 0.65, into: surfaces.output, graph: &graph, to: surfaces.naturalB)
                    }
                }
            }

            [32, 192].forEach { count in
                registerMetalWorkload("RenderedImageTransition.shardBreak", tags: ["shards": "\(count)", "resolution": resolution]) { () async throws(RenderingError) in
                    let surfaces = try sharedSurfaces(width: width, height: height)
                    let library = try EffectLibrary.pipelineLibrary(on: surfaces.device)
                    let prepared = try await ShardTransition(count: count, seed: 7).prepare(in: library, pixelFormat: surfaces.output.pixelFormat)
                    let transition = RenderedImageTransition.shardBreak(prepared)
                    return WorkloadDescriptor(label: "Transition.shardBreak", outputTexture: surfaces.output, trackedAllocations: surfaces.allocations) { frame, graph throws(RenderingError) in
                        try transition.encode(from: surfaces.naturalA, progress: frame == 0 ? 0.35 : 0.65, into: surfaces.output, graph: &graph, to: surfaces.naturalB)
                    }
                }
            }
        }
    }
}
