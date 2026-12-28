internal import Benchmark
internal import BenchmarkSupport
internal import Effects
internal import Foundation
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import Vector
internal import VectorLayout
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let solidLetter = LayerBody(
    outline: .picture, surface: LayerSurface(profile: LayerProfile(rise: 8, width: 16), material: .opaque(.stated(Color(.displayP3, red: 0.95, green: 0.92, blue: 0.88)))),
    styles: [.wall(Color(.displayP3, red: 0.28, green: 0.32, blue: 0.45), by: CGSize(width: 96, height: 128))])

private let atlasGlyphs = 32

private func sampleGlyphOutlines(_ count: Int) -> [GlyphOutline] {
    (0..<count).map { index in
        let angle = Float(index) * 0.4
        let center = SIMD2<Float>(0.5, 0.5)
        let radius: Float = 0.34
        let first = center + radius * SIMD2(cos(angle), sin(angle))
        let second = center + radius * SIMD2(cos(angle + 2.094), sin(angle + 2.094))
        let third = center + radius * SIMD2(cos(angle + 4.188), sin(angle + 4.188))
        let contour: [VectorSegment] = [
            .quadratic(first, (first + second) * 0.5 + SIMD2(0.08, -0.06), second), .quadratic(second, (second + third) * 0.5 + SIMD2(-0.06, 0.08), third),
            .quadratic(third, (third + first) * 0.5 + SIMD2(0.05, 0.05), first)
        ]
        return GlyphOutline(contours: [contour])
    }
}

private let charcoal: vector_medium = {
    var medium = vector_medium()
    (medium.compliance, medium.response, medium.softness) = (0.9, 1.2, 4e-6)
    (medium.tilt_loss, medium.tilt_reach) = (0.5, 1.5e-4)
    (medium.grain, medium.grain_size, medium.grain_detail) = (2.5e-5, SIMD2(6e-4, 2.5e-4), 2)
    (medium.pigment, medium.hiding, medium.seed) = (6, 1.2, 3)
    return medium
}()

private let screenPage: vector_page = {
    let pixel: Float = 0.0254 / 96
    var page = vector_page()
    (page.across, page.down, page.unit) = (packed_float3(x: pixel, y: 0, z: 0), packed_float3(x: 0, y: pixel, z: 0), pixel)
    (page.tooth.height, page.tooth.size, page.tooth.detail, page.tooth.roughness) = (6e-5, SIMD2(1.6e-3, 1.6e-3), 5, 0.6)
    return page
}()

private func pageHeights(on device: any MTLDevice) throws(RenderingError) -> (texture: any MTLTexture, passes: [Pass]) {
    let picture = try scalarR16Texture(device: device, width: 256, height: 256, frame: 0)
    let heights = try MipPyramid(width: 256, height: 256, pixelFormat: .rgba16Float, on: device).texture
    return (heights, try VectorDeposit.heights(of: picture, into: heights))
}

private func sampleLines(_ count: Int, resolution: Resolution, frame: Int) -> [VectorLine] {
    (0..<count).map { index in
        let baseline = Float(resolution.height) * (Float(index) + 0.5) / Float(max(1, count))
        let points = (0..<12).map { step in
            let progress = Float(step) / 11
            let place = SIMD2(Float(resolution.width) * (0.05 + 0.9 * progress), baseline + sin(progress * 9 + Float(index + frame)) * 28)
            return VectorLine.Point(place, width: 0.5 + 0.6 * sin(progress * .pi))
        }
        return switch index % 3 {
        case 0: VectorLine(points, stroke: VectorStroke(width: 8), color: SIMD4(0.2, 0.75, 0.95, 1), shown: frame == 0 ? 0.65 : 0.9)
        case 1: VectorLine(points, stroke: VectorStroke(width: 8), color: SIMD4(0.18, 0.14, 0.12, 0.9), medium: charcoal, lean: SIMD2(0.2, -0.15), shown: frame == 0 ? 0.75 : 1)
        default:
            VectorLine(
                points, stroke: VectorStroke(width: 8, style: VectorStrokeStyle(end: vector_end(cap: .round, arrow: SIMD2(6, 4), arrowLean: 0.5))), color: SIMD4(0.95, 0.6, 0.2, 0.9),
                pulses: .init(color: SIMD4(1, 0.95, 0.6, 1), spacing: 32, length: 10, passed: Double(frame) * 24))
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal func registerVector() {
    registerScenes()
    registerGlyphs()
    registerStrokes()
}

private func registerScenes() {
    let resolution = Resolution.fullHD
    [8, 64, 1_024].forEach { count in
        let name = "VectorDrawing.init"
        Benchmark(name, configuration: Measurement.current.configuration(tags: ["nodes": "\(count)"])) { (_: Benchmark, nodes: [VectorNode]) in
            blackHole(Result { () throws(RenderingError) in try VectorDrawing(nodes) })
        } setup: {
            vectorNodes(count, resolution: resolution)
        }?.afterMeasuring([VectorNode].self) { nodes in
            let drawing = try VectorDrawing(nodes)
            let (same, moved) = (try VectorDrawing(nodes, after: drawing).changed, try VectorDrawing(vectorNodes(count, resolution: resolution, phase: 0.25), after: drawing).changed)
            let claims = [
                Claim("nodes drawn", Float(drawing.nodeCount), in: Float(count)...Float(count)), Claim("width that differs in the same drawing", same.z - same.x, in: 0...0),
                Claim("width that differs once it moved", min(moved.z - moved.x, .greatestFiniteMagnitude), in: 1...(.greatestFiniteMagnitude))
            ]
            try hold(claims, for: name, at: 0)
        }
    }

    [64, 1_024].forEach { count in
        [("held", false), ("changed", true)].forEach { regime, changes in
            registerMetalWorkload("Pass.vector", tags: ["nodes": "\(count)", "scene": regime]) { resolution async throws(RenderingError) in
                let nodes = [Float(0), 0.25].map { phase in vectorNodes(count, resolution: resolution, phase: phase) }
                let held = try resolution.vectorScene(nodes[0])
                let output = try resolution.output()
                return Workload(passes: { step throws(RenderingError) in [.vector(changes ? try resolution.vectorScene(nodes[cycling: step]) : held, into: output)] }) { _, read in
                    let picture = try await read(output)
                    let overlap = Float(count) * vectorPathArea / Float(resolution.width * resolution.height)
                    return [Claim("mean coverage", picture.mean().w, in: (0.4 * (1 - exp(-overlap)))...1), Claim("light", picture.light, in: 0.02...1)]
                }
            }
        }
    }
}

private func registerGlyphs() {
    registerMetalWorkload("GlyphAtlas.buildAndRender", tags: ["glyphs": "\(atlasGlyphs)"]) { resolution async throws(RenderingError) in
        let output = try resolution.output()
        let built = try GlyphAtlas.build(sampleGlyphOutlines(atlasGlyphs), tile: SIMD2(64, 64), columns: 8, distanceRange: 6, on: output.device)
        let (session, frame) = (ComputeEffectSession(device: output.device), EffectFrame(covering: output))
        return Workload(into: output) { step, graph throws(RenderingError) in
            let letter = solidLetter.with { letter in letter.outline = .figures([.traced(TracedOutline(of: step % atlasGlyphs, in: built.atlas, frame: frame.bounds))]) }
            try graph.encode([built.pass])
            try letter.encode(EffectTextures(picture: built.atlas.texture, destination: output, session: session), in: frame, into: &graph)
        } answer: { _, picture in
            [picture.drawn(on: 0.005...1)]
        }
    }

    [64, 512].forEach { glyphCount in
        registerMetalWorkload("GlyphField.pass", tags: ["glyphs": "\(glyphCount)"]) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let outlines = sampleGlyphOutlines(16)
            let fields = try [Float(0), 0.04].map { shift throws(RenderingError) in
                let cols = outlines.count
                let rows = max(1, (glyphCount + cols - 1) / cols)
                let placed = (0..<glyphCount).map { index in
                    let col = Float(index % cols)
                    let row = Float(index / cols)
                    let scaleX = 1.6 / Float(cols)
                    let scaleY = 1.6 / Float(rows)
                    let offsetX = -0.85 + col * (1.7 / Float(cols)) + shift
                    let offsetY = -0.85 + row * (1.7 / Float(rows))
                    let matrix = simd_float4x4(columns: (SIMD4(scaleX, 0, 0, 0), SIMD4(0, scaleY, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(offsetX, offsetY, 0, 1)))
                    return (outline: outlines[index % outlines.count], clipTransform: matrix)
                }
                return try GlyphField(placed, color: SIMD4(0.92, 0.94, 0.98, 1), on: output.device)
            }
            return Workload(into: output) { step, graph throws(RenderingError) in
                try graph.encode(fields[cycling: step].pass(into: output, load: .clear))
            } answer: { _, picture in
                let ink = picture.mean()
                return [Claim("coverage", ink.w, in: 0.03...0.5), Claim("red over coverage", ink.x / ink.w, in: 0.9...0.94), Claim("blue over coverage", ink.z / ink.w, in: 0.96...1)]
            }
        }
    }
}

private func registerStrokes() {
    [32, 256].forEach { count in
        registerMetalWorkload("VectorLine.pass", tags: ["lines": "\(count)"]) { resolution async throws(RenderingError) in
            let output = try resolution.output()
            let lines = (0...1).map { frame in sampleLines(count, resolution: resolution, frame: frame) }
            return Workload(into: output) { step, graph throws(RenderingError) in
                try graph.encode(VectorLine.pass(lines[cycling: step], into: output, page: screenPage, load: .clear, graph: &graph))
            } answer: { _, picture in
                [picture.drawn(on: 0.005...0.98)]
            }
        }
    }

    [false, true].forEach { pictured in
        registerMetalWorkload("VectorDeposit.drawn", tags: ["page": pictured ? "picture" : "felt"]) { resolution async throws(RenderingError) in
            let surfaces = try sharedSurfaces(resolution, of: .cutout)
            let heights = try pictured ? pageHeights(on: surfaces.device) : nil
            var page = screenPage
            page.tooth.picture = pictured ? SIMD2(repeating: 0.02) : .zero
            let deposit = VectorDeposit(medium: charcoal, page: page, heights: heights?.texture, color: SIMD4(0.16, 0.14, 0.12, 0.92))
            return Workload(into: surfaces.output) { step, graph throws(RenderingError) in
                try graph.encode((heights?.passes ?? []) + [deposit.drawn(VectorDeposit.Stroke(coverage: surfaces.natural[cycling: step]), into: surfaces.output)])
            } answer: { _, picture in
                [picture.drawn(on: 0.005...0.98)]
            }
        }
    }
}
