internal import BenchmarkSupport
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
    let sides = corners.indices.map { side in
        let (start, end) = (corners[side], corners[(side + 1) % corners.count])
        let middle: SIMD2<Float> = 0.5 * (start + end)
        let way = SIMD2<Float>(cos(Float(side)), sin(Float(side)))
        return VectorSegment.quadratic(start, middle + 0.1 * way, end)
    }
    return GlyphOutline(contours: [sides])
}

func discs(_ count: Int, in size: SIMD2<Int> = Stage.fullHD, moved phase: Float = 0) -> [VectorNode] { (0..<count).map { index in disc(index, in: size, moved: phase) } }

private func disc(_ index: Int, in size: SIMD2<Int>, moved phase: Float) -> VectorNode {
    let extent = SIMD2<Float>(size)
    let turn = 0.618_034 * Float(index) + phase
    let share = turn - turn.rounded(.down)
    let down = 1.7 * turn
    let center = extent * SIMD2(share, down - down.rounded(.down))
    let radius = 24 + 18 * Float(index % 9)
    let corners = [SIMD2<Float>(1, 0), SIMD2(0, 1), SIMD2(-1, 0), SIMD2(0, -1)].map { way in center + radius * way }
    let segments = corners.indices.map { quadrant in
        let (start, end) = (corners[quadrant], corners[(quadrant + 1) % corners.count])
        return VectorSegment.cubic(start, start + 0.552_284_8 * (end - center), end + 0.552_284_8 * (start - center), end)
    }
    return .fill(VectorPath(segments), with: VectorPaint(SIMD4(share, 0.45, 1 - share, 0.85)), rule: index.isMultiple(of: 3) ? .even_odd : .nonzero)
}

private func lines(_ count: Int, at step: Int, in extent: SIMD2<Float>) -> [VectorLine] {
    let segments = 11
    return (0..<count).map { index in
        let baseline = extent.y * (Float(index) + 0.5) / Float(count)
        let points = (0...segments).map { place in
            let share = Float(place) / Float(segments)
            let across = extent.x * (0.05 + 0.9 * share)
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
    var hand = try vector_hand.hatching.measured(from: VectorPenLine.drawn(practice, by: .outline).map(\.samples))
    hand.unit = 0.0254 / 300
    return HandDrawing(layers: layers, hand: hand, medium: medium, paper: .rough, width: 5, color: SIMD4(0.03, 0.03, 0.03, 1))
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

extension Workload {
    @ListBuilder<Workload> static var vector: [Self] {

        // --- [FILLS]

        let shapes = 1_024
        Self(passes: VectorScene.self, "held-\(shapes)-shapes") { stage in
            let scene = VectorScene(try VectorDrawing(discs(shapes, in: stage.size)), view: VectorView(extent: SIMD2<UInt32>(clamping: stage.size)))
            let passes = [Pass.vector(scene, into: stage.output)]
            return { _ in passes }
        }.shows(moving: [.timed, .instructions], light: 0.2...2, detail: 0.05...1, changed: 0.9...1)
        Self(passes: VectorScene.self, "changed-\(shapes)-shapes") { stage in
            let view = VectorView(extent: SIMD2<UInt32>(clamping: stage.size))
            let nodes = [Float(0), 0.25].map { phase in discs(shapes, in: stage.size, moved: phase) }
            return { step throws(RenderingError) in [.vector(VectorScene(try VectorDrawing(nodes[step % nodes.count]), view: view), into: stage.output)] }
        }.shows(moving: [.instructions], light: 0.2...2, detail: 0.05...1, changed: 0.9...1)
        let edits: KeyValuePairs<String, Bool> = ["full": false, "cropped": true]
        edits.map { name, cropped in
            Self(passes: VectorScene.self, "\(name)-edit-of-\(shapes)-shapes") { stage in
                let view = VectorView(extent: SIMD2<UInt32>(clamping: stage.size))
                let original = discs(shapes, in: stage.size)
                let moved = Array(original.dropLast()) + [disc(shapes - 1, in: stage.size, moved: 0.005)]
                let before = try VectorDrawing(original)
                let after = try VectorDrawing(moved, after: before)
                let backing = try stage.device.texture(.rgba16Float, stage.size.x, stage.size.y, storage: .private)
                _ = try await stage.renderer.run([.vector(VectorScene(before, view: view), into: backing)])
                let copy = Pass.copy(from: backing, to: stage.output)
                let changes = [(nodes: moved, prior: before), (nodes: original, prior: after)]
                return { step throws(RenderingError) in
                    let change = changes[step % changes.count]
                    let next = try VectorDrawing(change.nodes, after: change.prior)
                    let region = cropped ? try view.showing(next.changed) : view
                    return switch region {
                    case let region?: [.vector(VectorScene(next, view: region), into: backing), copy]
                    case nil: throw .unmet(.parameters)
                    }
                }
            }.shows(moving: [.timed, .instructions], light: 0.2...2, detail: 0.05...1, changed: 0.9...1) { stage, picture, step in
                var nodes = discs(shapes, in: stage.size)
                nodes[shapes - 1] = disc(shapes - 1, in: stage.size, moved: step.isMultiple(of: 2) ? 0.005 : 0)
                let full = VectorScene(try VectorDrawing(nodes), view: VectorView(extent: SIMD2<UInt32>(clamping: stage.size)))
                let expected = try stage.device.output(.rgba16, stage.size.x, stage.size.y)
                _ = try await stage.renderer.run([.vector(full, into: expected)])
                return try picture == expected.raster(.rgba16)
            }
        }

        // --- [LETTERS]

        let (tile, columns) = (SIMD2<UInt16>(64, 64), UInt16(8))
        let width = min(Int(columns), outlines.count)
        let size = SIMD2(Int(tile.x) * width, Int(tile.y) * ((outlines.count - 1) / width + 1))
        Self(GlyphAtlas.self, "\(outlines.count)-outlines") { stage in
            let built = try GlyphAtlas.build(outlines, tile: tile, columns: columns, distanceRange: 6, on: stage.device)
            return { _, graph throws(RenderingError) in try graph.encode([built.pass, .copy(from: built.atlas.texture, to: stage.output)]) }
        }.shows(size: size, light: 0.05...2, detail: 0.01...1, changed: 0.8...1)
        Self(GlyphField.self, "512-letters") { stage in
            let placed = (0..<512).map { index in
                let (column, row) = (Float(index % 16), Float(index / 16))
                let place = simd_float4x4(columns: (SIMD4(0.1, 0, 0, 0), SIMD4(0, 0.05, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(0.106 * column - 0.85, 0.053 * row - 0.85, 0, 1)))
                return (outline: outlines[index % 16], clipTransform: place)
            }
            let field = try GlyphField(placed, color: SIMD4(0.92, 0.94, 0.98, 1), on: stage.device)
            return { _, graph throws(RenderingError) in try graph.encode(field.pass(into: stage.output, load: .clear)) }
        }.shows(moving: [.timed, .instructions], light: 0.05...1.2, detail: 0.01...1.5, changed: 0.8...1)

        // --- [STROKES]

        Self(VectorLine.self, "256-lines") { stage in
            let strokes = (0..<2).map { step in lines(256, at: step, in: SIMD2<Float>(stage.size)) }
            let sheet = page()
            return { step, graph throws(RenderingError) in try graph.encode(VectorLine.pass(strokes[step % strokes.count], into: stage.output, page: sheet, load: .clear, graph: &graph)) }
        }.shows(moving: [.timed, .instructions], light: 0.05...1.5, detail: 0.05...2, changed: 0.8...1)
        let papers: KeyValuePairs<String, Float?> = ["felt": nil, "a-picture": 0.02]
        papers.map { name, repeatLength in
            Self(VectorDeposit.self, "charcoal-on-\(name)") { stage in
                func pyramid() async throws(any Error) -> any MTLTexture {
                    let size = SIMD2(repeating: 256)
                    let texture = try MipPyramid(width: size.x, height: size.y, pixelFormat: .rgba16Float, on: stage.device).texture
                    _ = try await stage.renderer.run(VectorDeposit.heights(of: try await stage.waves(size), into: texture))
                    return texture
                }
                let heights = repeatLength == nil ? nil : try await pyramid()
                let deposit = VectorDeposit(medium: .charcoal, page: page(repeating: repeatLength ?? 0), heights: heights, color: SIMD4(0.16, 0.14, 0.12, 0.92))
                return { step, graph throws(RenderingError) in try graph.encode(.plan(deposit.plan(.init(coverage: stage.photograph(at: step)), into: [.picture: stage.output]))) }
            }.shows(.cutout, light: 0.001...1, detail: 0.001...2, changed: 0.3...1)
        }
        let media: KeyValuePairs<String, vector_medium> = ["graphite": .pencil_2b, "chalk": .chalk, "ink": .dipPen]
        media.map { name, medium in
            Self(passes: HandDrawing.self, name) { stage in
                let drawing = try portrait(in: medium)
                return { step in [drawing.pass(of: stage.photograph(at: step), into: stage.output)] }
            }.shows(moving: [.timed, .instructions], light: 0.001...1, detail: 0.005...3, changed: 0.5...1)
        }
    }
}
