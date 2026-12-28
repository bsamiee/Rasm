internal import Darwin
internal import Effects
internal import Fixtures
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import ParametersLayout
internal import Rendering
internal import Vector
internal import VectorLayout
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let outlines = (0..<32).map { index in
    let corners = (0..<3).map { corner in
        let angle = 0.4 * Float(index) + 2.094 * Float(corner)
        return SIMD2<Float>(0.5 + 0.34 * cos(angle), 0.5 + 0.34 * sin(angle))
    }
    let sides = (0..<3).map { side in
        let (start, end) = (corners[side], corners[(side + 1) % 3])
        let middle: SIMD2<Float> = 0.5 * (start + end)
        let way = SIMD2<Float>(cos(Float(side)), sin(Float(side)))
        return VectorSegment.quadratic(start, middle + 0.1 * way, end)
    }
    return GlyphOutline(contours: [sides])
}

func discs(_ count: Int, moved phase: Float = 0) -> [VectorNode] {
    (0..<count).map { index in
        let turn = 0.618_034 * Float(index) + phase
        let share = turn - turn.rounded(.down)
        let down = 1.7 * turn
        let center: SIMD2<Float> = SIMD2(1_920, 1_080) * SIMD2(share, down - down.rounded(.down))
        let radius = 24 + 18 * Float(index % 9)
        let corners = [SIMD2<Float>(1, 0), SIMD2(0, 1), SIMD2(-1, 0), SIMD2(0, -1)].map { way in center + radius * way }
        let segments = corners.indices.map { quadrant in
            let (start, end) = (corners[quadrant], corners[(quadrant + 1) % 4])
            return VectorSegment.cubic(start, start + 0.552_284_8 * (end - center), end + 0.552_284_8 * (start - center), end)
        }
        return .fill(VectorPath(segments), with: VectorPaint(SIMD4(share, 0.45, 1 - share, 0.85)), rule: index.isMultiple(of: 3) ? .even_odd : .nonzero)
    }
}

private func lines(_ count: Int, at step: Int) -> [VectorLine] {
    (0..<count).map { index in
        let baseline = 1_080 * (Float(index) + 0.5) / Float(count)
        let points = (0..<12).map { place in
            let share = Float(place) / 11
            let across: Float = 1_920 * (0.05 + 0.9 * share)
            let down: Float = baseline + 28 * sin(9 * share + Float(index + step))
            return VectorLine.Point(SIMD2(across, down), width: 0.5 + 0.6 * sin(.pi * share))
        }
        let plain = VectorLine(points, stroke: VectorStroke(width: 8), color: SIMD4(0.2, 0.75, 0.95, 1), shown: 0.9)
        return switch index % 3 {
        case 0: plain
        case 1: VectorLine(points, stroke: VectorStroke(width: 8), color: SIMD4(0.18, 0.14, 0.12, 0.9), medium: .charcoal, lean: SIMD2(0.2, -0.15))
        default:
            VectorLine(
                points, stroke: VectorStroke(width: 8, style: VectorStrokeStyle(end: vector_end(cap: .round, arrow: SIMD2(6, 4), arrowLean: 0.5))), color: SIMD4(0.95, 0.6, 0.2, 0.9),
                pulses: .init(color: SIMD4(1, 0.95, 0.6, 1), spacing: 32, length: 10, passed: 24 * Double(step)))
        }
    }
}

private func page(repeating tooth: Float = 0) -> vector_page {
    let pixel: Float = 0.0254 / 96
    var page = vector_page()
    (page.across, page.down, page.unit) = (packed_float3(x: pixel, y: 0, z: 0), packed_float3(x: 0, y: pixel, z: 0), pixel)
    page.tooth = .rough
    page.tooth.picture = SIMD2(repeating: tooth)
    return page
}

private func portrait(in medium: vector_medium) throws(RenderingError) -> HandDrawing {
    let shades: [(angle: Float, onset: Float, full: Float)] = [(0.6, 0.15, 0.9), (-0.5, 0.5, 1)]
    let layers = shades.map { layer in
        var rows = imaging_stripes()
        (rows.spacing, rows.pitch, rows.angle, rows.middle, rows.reach, rows.course) = (7, 8, layer.angle, 0.5, 4, .form(smoothing: 0.02))
        return HandDrawing.Layer(rows: rows, onset: layer.onset, full: layer.full)
    }
    let practice = (0..<10).map { index in
        let (start, turn) = (SIMD2(12 * Float(index), 10), 0.3 * Float(index))
        let way = SIMD2<Float>(cos(turn), sin(turn))
        let end = start + 40 * way
        let segment: VectorSegment = index.isMultiple(of: 3) ? .quadratic(start, SIMD2(end.x, start.y - 30), end) : .line(start, end)
        return VectorPath([segment])
    }
    var hand = vector_hand.hatching.measured(from: try VectorPenLine.drawn(practice, by: .outline).map(\.samples))
    hand.unit = 0.0254 / 300
    return HandDrawing(layers: layers, hand: hand, medium: medium, paper: .rough, width: 5, color: SIMD4(0.03, 0.03, 0.03, 1))
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

extension Workload {
    @ListBuilder<Workload> static var vector: [Self] {
        let view = VectorView(extent: SIMD2(1_920, 1_080))
        Self.passes("VectorScene", "held-1024-shapes") { stage in
            let scene = VectorScene(try VectorDrawing(discs(1_024)), view: view)
            return { _ in [.vector(scene, into: stage.output)] }
        }.with { scene in scene.costs = [.timed, .instructions] }.shows(light: 0.2...2, detail: 0.05...1, changed: 0.9...1)
        Self.passes("VectorScene", "changed-1024-shapes") { stage in
            let nodes = [Float(0), 0.25].map { phase in discs(1_024, moved: phase) }
            return { step throws(RenderingError) in [.vector(VectorScene(try VectorDrawing(nodes[step % 2]), view: view), into: stage.output)] }
        }.with { scene in scene.costs = [.instructions] }.shows(light: 0.2...2, detail: 0.05...1, changed: 0.9...1)

        // --- [LETTERS]

        Self("GlyphAtlas", "32-outlines") { stage in
            let built = try GlyphAtlas.build(outlines, tile: SIMD2(64, 64), columns: 8, distanceRange: 6, on: stage.device)
            return { _, graph throws(RenderingError) in try graph.encode([built.pass, .copy(from: built.atlas.texture, to: stage.output)]) }
        }.with { atlas in atlas.size = SIMD2(512, 256) }.shows(light: 0.05...2, detail: 0.01...1, changed: 0.8...1)
        Self("GlyphField", "512-letters") { stage in
            let placed = (0..<512).map { index in
                let (column, row) = (Float(index % 16), Float(index / 16))
                let place = simd_float4x4(columns: (SIMD4(0.1, 0, 0, 0), SIMD4(0, 0.05, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(0.106 * column - 0.85, 0.053 * row - 0.85, 0, 1)))
                return (outline: outlines[index % 16], clipTransform: place)
            }
            let field = try GlyphField(placed, color: SIMD4(0.92, 0.94, 0.98, 1), on: stage.device)
            return { _, graph throws(RenderingError) in try graph.encode(field.pass(into: stage.output, load: .clear)) }
        }.with { field in field.costs = [.timed, .instructions] }.shows(light: 0.05...1.2, detail: 0.01...1.5, changed: 0.8...1)

        // --- [STROKES]

        Self("VectorLine", "256-lines") { stage in
            { step, graph throws(RenderingError) in try graph.encode(VectorLine.pass(lines(256, at: step % 2), into: stage.output, page: page(), load: .clear, graph: &graph)) }
        }.with { lines in lines.costs = [.timed, .instructions] }.shows(light: 0.05...1.5, detail: 0.05...2, changed: 0.8...1)
        Self("VectorDeposit", "charcoal-on-felt") { stage in
            let deposit = VectorDeposit(medium: .charcoal, page: page(), color: SIMD4(0.16, 0.14, 0.12, 0.92))
            return { step, graph throws(RenderingError) in try graph.encode(deposit.drawn(VectorDeposit.Stroke(coverage: stage.photographs[step % 2]), into: stage.output)) }
        }.with { deposit in deposit.subject = .cutout }.shows(light: 0.001...1, detail: 0.001...2, changed: 0.3...1)
        Self("VectorDeposit", "charcoal-on-a-picture") { stage in
            let heights = try MipPyramid(width: 256, height: 256, pixelFormat: .rgba16Float, on: stage.device).texture
            _ = try await stage.renderer.run(VectorDeposit.heights(of: try await stage.waves(SIMD2(256, 256)), into: heights))
            let deposit = VectorDeposit(medium: .charcoal, page: page(repeating: 0.02), heights: heights, color: SIMD4(0.16, 0.14, 0.12, 0.92))
            return { step, graph throws(RenderingError) in try graph.encode(deposit.drawn(VectorDeposit.Stroke(coverage: stage.photographs[step % 2]), into: stage.output)) }
        }.with { deposit in deposit.subject = .cutout }.shows(light: 0.001...1, detail: 0.001...2, changed: 0.3...1)
        let media: KeyValuePairs<String, vector_medium> = ["graphite": .pencil_2b, "chalk": .chalk, "ink": .dipPen]
        media.map { name, medium in
            Self.passes("HandDrawing", name) { stage in
                let drawing = try portrait(in: medium)
                return { step in [drawing.pass(of: stage.photographs[step % 2], into: stage.output)] }
            }.with { drawing in drawing.costs = [.timed, .instructions] }.shows(light: 0.001...1, detail: 0.005...3, changed: 0.5...1)
        }
    }
}
