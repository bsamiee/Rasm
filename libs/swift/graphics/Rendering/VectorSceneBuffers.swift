internal import Concurrency
@unsafe @preconcurrency public import Metal
internal import ShadingLayout
internal import VectorLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct VectorSceneBuffers: Sendable {
    let outlines: VectorOutlineBuffers
    fileprivate let paint: VectorPaintBuffers
    let scene: VectorScene
    let owner: FrameHistory

    var resolveBuffers: [any MTLBuffer] {
        [paint.view, paint.shapes, paint.placements, outlines.tiles, outlines.segments, paint.bins, paint.references, paint.paints, paint.stops, paint.meshPoints, paint.meshHulls, paint.areas]
    }

    public var reads: [PassResourceUsage] { resolveBuffers.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) } + scene.imageReads }

    public func bindResolve(output: any MTLTexture, into graph: inout PassGraph) throws(RenderingError) -> (tables: [any MTL4ArgumentTable], usages: [PassResourceUsage]) {
        try RenderingError.require(graph.history === owner, .sameQueue)
        try scene.match(output)
        scene.images.forEach { graph.residency.retain($0) }
        let origin = try graph.scratch.allocate(SIMD3<UInt32>.zero).binding
        let step = MemoryLayout<vector_resolve_request>.stride
        let colors = try graph.buffer(of: SIMD4<Float>.self, count: paint.requests.length > step ? output.width * output.height : 1, label: "VectorColors")
        let bound = (resolveBuffers + [colors]).map { BufferBinding.buffer($0) }
        let tail = Array(repeating: BufferBinding.address(0), count: Int(grid_origin_slot) - bound.count - 1) + [origin]
        let tables = try stride(from: 0, to: paint.requests.length, by: step).map { offset throws(RenderingError) in
            try graph.argumentTable(buffers: bound + [.buffer(paint.requests, offset: offset)] + tail, textures: [output])
        }
        return (tables: tables, usages: reads + [PassResourceUsage(resource: output, access: .write(stages: .dispatch)), PassResourceUsage(resource: colors, access: .readWrite(stages: .dispatch))])
    }

    public func distances(toPathAt position: Int, within reach: Float, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.require(target.width == scene.view.width && target.height == scene.view.height, .matchingExtent)
        try RenderingError.require(scene.pathIndices.indices.contains(position) && reach.isFinite && reach >= 0, .parameters)
        let shape = Int(scene.records.bodies[position])
        let extent = scene.arrangement.placements[shape].outline.extent
        let rounds = vector_distance_rounds(scene.view, outlines.totals, extent, reach)
        let height = rounds > 1 ? Int(scene.view.tileGrid.y) : target.height
        let progress = rounds > 1 ? target.width * height * MemoryLayout<vector_distance_cursor>.stride : 0
        let tiles = Int(extent.x) * Int(extent.y)
        let segments = tiles > 0 ? Int(outlines.totals.segments) : 0
        let windows = segments > 0 ? vector_segment_windows(outlines.totals) : 0
        let probing = (windows > 1 ? segments : 1) * MemoryLayout<vector_exposure_cursor>.stride
        let exposures = Pass.Transient(bytes: max(segments, 1) * MemoryLayout<vector_exposure>.stride, label: "VectorExposures")
        let occupied = Pass.Transient(bytes: max(probing, tiles * MemoryLayout<UInt32>.stride + progress), label: "VectorOccupancy")
        let request = Pass.Argument.value(vector_distance_request(shape: UInt32(shape), reach: reach))
        let placed: [Pass.Binding: Pass.Argument] = [.buffer(2): .buffer(outlines.placements), .buffer(3): .buffer(outlines.tiles), .buffer(5): request]
        let traced = placed.merging([
            .buffer(0): .buffer(paint.view), .buffer(1): .buffer(paint.shapes), .buffer(4): .buffer(outlines.segments), .buffer(6): .transient(exposures), .buffer(7): .transient(occupied)
        ]) { first, _ in first }
        func summed(down: UInt32, lines: UInt32) -> Pass {
            Pass(
                "vector_occupancy", bindings: placed.merging([.buffer(6): .transient(occupied), .buffer(7): .value(down)]) { first, _ in first }, library: .rendering,
                grid: .threads(MTLSize(width: Int(lines), height: 1, depth: 1)))
        }
        let measured = traced.merging([.texture(0): .texture(target), .buffer(8): .buffer(paint.areas)]) { first, _ in first }
        let sums: [Pass] = tiles == 0 ? [] : [summed(down: 0, lines: extent.y), summed(down: 1, lines: extent.x)]
        let edges: [Pass] = (0..<windows).map { round in
            let origin = SIMD3<UInt32>(0, windows > 1 ? round + 1 : 0, 0)
            let bindings = traced.merging([.buffer(Int(grid_origin_slot)): .value(origin)]) { _, value in value }
            return Pass("vector_exposures", bindings: bindings, library: .rendering, grid: .threads(MTLSize(width: segments, height: 1, depth: 1)))
        }
        return edges + sums
            + stride(from: 0, to: target.height, by: height).flatMap { row in
                let grid = MTLSize(width: target.width, height: min(height, target.height - row), depth: 1)
                return (0..<rounds).map { round in
                    let origin = SIMD3<UInt32>(0, UInt32(row), rounds > 1 ? round + 1 : 0)
                    let bindings = measured.merging([.buffer(Int(grid_origin_slot)): .value(origin)]) { _, value in value }
                    return Pass("vector_distance", bindings: bindings, library: .rendering, grid: .threads(grid))
                }
            }
    }
}

struct VectorOutlineBuffers: Sendable {
    fileprivate let arrangement: VectorArrangement
    fileprivate let library: PipelineLibrary
    fileprivate let tolerance: Float
    let totals: vector_totals
    let placements: any MTLBuffer
    let tiles: any MTLBuffer
    let dense: any MTLBuffer
    let segments: any MTLBuffer
}

private struct VectorPaintBuffers: Sendable {
    let view: any MTLBuffer
    let shapes: any MTLBuffer
    let placements: any MTLBuffer
    let paints: any MTLBuffer
    let stops: any MTLBuffer
    let meshPoints: any MTLBuffer
    let meshHulls: any MTLBuffer
    let bins: any MTLBuffer
    let references: any MTLBuffer
    let areas: any MTLBuffer
    let requests: any MTLBuffer
}

actor VectorPreparation {
    private struct Key: Hashable {
        let scene: ObjectIdentifier
        let library: ObjectIdentifier
    }

    private let device: any MTLDevice
    private let preparations = SharedTasks<Key, VectorSceneBuffers, RenderingError>()
    private var last: VectorSceneBuffers?
    private var outlines: VectorOutlineBuffers?

    init(device: any MTLDevice) { self.device = device }

    func prepared(for scene: VectorScene, library: PipelineLibrary, ring: FrameRing) async throws(RenderingError) -> VectorSceneBuffers {
        switch last {
        case let held? where held.scene === scene && held.outlines.library === library: held
        default:
            try await preparations.value(for: Key(scene: ObjectIdentifier(scene), library: ObjectIdentifier(library))) { [self] () async throws(RenderingError) in
                try await prepare(scene, library: library, ring: ring)
            }
        }
    }

    private func prepare(_ scene: VectorScene, library: PipelineLibrary, ring: FrameRing) async throws(RenderingError) -> VectorSceneBuffers {
        let geometry = try await outlined(scene, library: library, ring: ring)
        let ready = VectorSceneBuffers(outlines: geometry, paint: try await painted(scene, outlines: geometry, library: library, ring: ring), scene: scene, owner: ring.history)
        last = ready
        return ready
    }

    private func outlined(_ scene: VectorScene, library: PipelineLibrary, ring: FrameRing) async throws(RenderingError) -> VectorOutlineBuffers {
        switch outlines {
        case let held? where held.arrangement === scene.arrangement && held.library === library && held.tolerance == scene.view.tolerance: return held
        default:
            let records = scene.records
            let arrangement = scene.arrangement
            let storage = arrangement.storage
            try RenderingError.require(vector_drawable(scene.view, storage), .parameters)
            func pipeline(_ name: String) async throws(RenderingError) -> any MTLComputePipelineState { try await library.pipeline(for: ComputeRequest(name)) }
            let shapes = try device.buffer(copying: records.shapes.span, label: "VectorShapes")
            let placements = try device.buffer(copying: arrangement.placements.span, label: "VectorPlacements")
            let curves = try device.buffer(copying: records.curves.span, label: "VectorCurves")
            let contours = try device.buffer(copying: records.contours.span, label: "VectorContours")
            let strokes = try device.buffer(copying: records.strokes.span, label: "VectorStrokes")
            let spans = try device.buffer(copying: arrangement.spans.span, label: "VectorSpans")
            let placedSpans = try device.buffer(copying: arrangement.placedSpans.span, label: "VectorPlacedSpans")
            let tiles = try device.buffer(of: vector_tile.self, count: Int(storage.tiles) + 1, label: "VectorTiles")
            let dense = try device.buffer(of: vector_tile_reference.self, count: Int(storage.tiles) + 1, label: "VectorDenseTiles")
            let totals = try device.buffer(of: vector_totals.self, count: 1, options: .storageModeShared, label: "VectorTotals")
            let dashes = try device.buffer(copying: records.dashes.span, label: "VectorDashes")
            let widths = try device.buffer(copying: records.widths.span, label: "VectorWidths")
            let uncounted = try device.buffer(of: vector_segment.self, count: 1, label: "VectorUncountedSegments")
            let arcsPerPiece: UInt32 = 4

            func placed(_ arcs: any MTLBuffer, count: Int, into segments: any MTLBuffer, capacity: UInt32) async throws(RenderingError) -> Pass {
                var view = scene.view
                view.segment_capacity = capacity
                return Pass(
                    pipeline: try await pipeline("vector_segments"),
                    bindings: [
                        .buffer(0): .buffer(try device.buffer(copying: view, label: "VectorView")), .buffer(2): .buffer(placements), .buffer(3): .buffer(tiles), .buffer(4): .buffer(segments),
                        .buffer(5): .buffer(arcs), .buffer(6): .buffer(totals)
                    ], grid: .threads(MTLSize(width: count, height: 1, depth: 1)))
            }

            func rows(_ name: String, _ bindings: [Pass.Binding: Pass.Argument], count: Int) async throws(RenderingError) -> Pass {
                Pass(pipeline: try await pipeline(name), bindings: bindings, grid: .cooperative(MTLSize(width: count, height: 1, depth: 1), simdgroups: 1))
            }

            func ran(_ passes: [Pass], _ label: String) async throws(RenderingError) {
                let submission = try await ring.submit(label: label) { graph throws(RenderingError) in try graph.encode(passes) }
                _ = try await ring.awaitCompletion(submission)
            }

            let outline: [Pass.Binding: Pass.Argument] = [
                .buffer(0): .buffer(try device.buffer(copying: scene.view, label: "VectorView")), .buffer(1): .buffer(shapes), .buffer(2): .buffer(placements), .buffer(3): .buffer(totals),
                .buffer(5): .buffer(curves), .buffer(6): .buffer(contours), .buffer(7): .buffer(spans), .buffer(8): .buffer(strokes), .buffer(11): .buffer(placedSpans)
            ]

            func traced(pieces listed: UInt32, arcs capacity: UInt32) async throws(RenderingError) -> (arcs: any MTLBuffer, totals: vector_totals) {
                let pieces = try device.buffer(of: vector_piece.self, count: Int(listed), label: "VectorPieces")
                let arcs = try device.buffer(of: vector_arc.self, count: Int(capacity), label: "VectorArcs")
                let cleared = [Pass.fill(tiles, range: 0..<tiles.length, value: 0), Pass.fill(totals, range: 0..<totals.length, value: 0)]
                let listing = outline.merging([.buffer(4): .buffer(pieces), .buffer(9): .buffer(dashes), .buffer(12): .value(listed)]) { shared, _ in shared }
                let drawing = outline.merging([.buffer(4): .buffer(arcs), .buffer(9): .buffer(pieces), .buffer(10): .buffer(widths), .buffer(12): .value(capacity)]) { shared, _ in shared }
                let counting =
                    storage.curves == 0
                    ? cleared
                    : cleared + [
                        Pass(pipeline: try await pipeline("vector_pieces"), bindings: listing, grid: .threads(MTLSize(width: Int(storage.curves), height: 1, depth: 1))),
                        Pass(pipeline: try await pipeline("vector_arcs"), bindings: drawing, grid: .threads(MTLSize(width: Int(listed), height: 1, depth: 1))),
                        try await placed(arcs, count: Int(capacity), into: uncounted, capacity: 0),
                        try await rows(
                            "vector_tiles",
                            [.buffer(2): .buffer(placements), .buffer(3): .buffer(tiles), .buffer(4): .buffer(totals), .buffer(5): .buffer(dense), .buffer(6): .value(storage.tiles + 1)],
                            count: records.shapes.count)
                    ]
                try await ran(counting, "VectorCounts")
                let found = unsafe totals.contents().load(as: vector_totals.self)
                try RenderingError.require(found.most != vector_shape.absent, .capacity(Int(found.most), limit: Int(vector_shape.absent) - 1))
                return found.pieces > listed || found.arcs > capacity
                    ? try await traced(pieces: max(found.pieces, listed), arcs: max(found.arcs, arcsPerPiece * min(found.pieces, vector_shape.absent / arcsPerPiece))) : (arcs, found)
            }

            let known = outlines.flatMap { held in held.arrangement === arrangement ? held.totals : nil } ?? vector_totals()
            let listed = max(known.pieces, storage.curves, min(arrangement.mostPieces, 1 << 16), 1)
            let (arcs, found) = try await traced(pieces: listed, arcs: max(known.arcs, arcsPerPiece * min(listed, vector_shape.absent / arcsPerPiece)))
            let segments = try device.buffer(of: vector_segment.self, count: Int(max(found.segments, 1)), label: "VectorSegments")
            try await ran(found.segments == 0 ? [] : [try await placed(arcs, count: Int(found.arcs), into: segments, capacity: found.segments)], "VectorSegments")
            let result = VectorOutlineBuffers(
                arrangement: arrangement, library: library, tolerance: scene.view.tolerance, totals: found, placements: placements, tiles: tiles, dense: dense, segments: segments)
            outlines = result
            return result
        }
    }

    private func painted(_ scene: VectorScene, outlines: VectorOutlineBuffers, library: PipelineLibrary, ring: FrameRing) async throws(RenderingError) -> VectorPaintBuffers {
        let grid = scene.view.tileGrid
        let pipeline = try await library.pipeline(for: ComputeRequest("vector_tile_bins"))
        var view = scene.view
        view.segment_capacity = max(outlines.totals.segments, 1)
        var tables = VectorPaintTables(
            stopCapacity: min(Int(UInt32.max), device.maxBufferLength / MemoryLayout<vector_ramp_stop>.stride),
            pointCapacity: min(Int(UInt32.max), device.maxBufferLength / MemoryLayout<vector_mesh_point>.stride))
        let paints = try scene.records.paints.map { paint throws(RenderingError) in try paint.record(into: &tables) }
        let (stops, points) = (max(tables.stops.count, 1), max(tables.meshPoints.count, 1))
        let kind = scene.resolveKind
        let resolves = vector_resolve_passes(kind, scene.arrangement.deepest)
        let requests = (0..<resolves).map { vector_resolve_at(kind, resolves, $0) }
        let texels = Int(view.tile_size) * Int(view.tile_size)
        let footprint = Int(vector_sample_rows) * Int(vector_sample_columns) * MemoryLayout<Int32>.stride
        let layered = scene.arrangement.storage.mask_depth > vector_mask_window || paints.contains { $0.kind == .mesh && vector_mesh_rounds($0.count, $0.columns) > 0 }
        var placements = layered ? scene.arrangement.placements : []
        let coverage =
            layered
            ? placements.withUnsafeMutableBufferPointer { placed in
                scene.records.shapes.withUnsafeBufferPointer { shapes in
                    paints.withUnsafeBufferPointer { colors in unsafe vector_layer_planes(view, shapes.baseAddress, colors.baseAddress, placed.baseAddress, outlines.totals.coverage) }
                }
            } : outlines.totals.coverage
        let planes = max(Int(coverage) * MemoryLayout<UInt32>.stride, Int(outlines.totals.checkpoints) * footprint)
        try RenderingError.require(planes <= device.maxBufferLength / texels, .capacity(planes, limit: device.maxBufferLength / texels))
        let buffers = VectorPaintBuffers(
            view: try device.buffer(copying: view, label: "VectorView"), shapes: try device.buffer(copying: scene.records.shapes.span, label: "VectorShapes"),
            placements: coverage == outlines.totals.coverage ? outlines.placements : try device.buffer(copying: placements.span, label: "VectorLayerPlacements"),
            paints: try device.buffer(copying: paints.span, label: "VectorPaints"), stops: try device.buffer(of: vector_ramp_stop.self, count: stops, label: "VectorStops"),
            meshPoints: try device.buffer(of: vector_mesh_point.self, count: points, label: "VectorMeshPoints"),
            meshHulls: try device.buffer(of: SIMD4<Float>.self, count: Int(vector_hulls_a_point) * points, label: "VectorMeshHulls"),
            bins: try device.buffer(of: vector_tile_bin.self, count: Int(grid.x) * Int(grid.y), label: "VectorTileBins"),
            references: try device.buffer(of: vector_tile_reference.self, count: Int(max(scene.arrangement.storage.references, 1)), label: "VectorTileReferences"),
            areas: try device.buffer(of: UInt32.self, count: max(texels * Int(coverage), 1), label: "VectorAreas"), requests: try device.buffer(copying: requests.span, label: "VectorResolveRequests"))
        let crossing = try await library.pipeline(for: ComputeRequest("vector_tile_rows"))
        let rows = try device.buffer(of: vector_tile_row.self, count: Int(grid.y), label: "VectorTileRows")
        let rowShapes = try device.buffer(of: UInt32.self, count: Int(max(scene.arrangement.storage.row_shapes, 1)), label: "VectorRowShapes")
        let painted = Pass.Argument.buffer(buffers.paints, accesses: scene.imageReads)
        let shared: [Pass.Binding: Pass.Argument] = [
            .buffer(0): .buffer(buffers.view), .buffer(1): .buffer(buffers.shapes), .buffer(2): .buffer(outlines.placements), .buffer(8): .buffer(rows), .buffer(9): .buffer(rowShapes)
        ]
        let tiled: [Pass.Binding: Pass.Argument] = [.buffer(3): .buffer(outlines.tiles), .buffer(5): .buffer(buffers.bins), .buffer(6): .buffer(buffers.references), .buffer(7): painted]
        let mixing: [Pass.Binding: Pass.Argument] = [
            .buffer(0): .buffer(buffers.view), .buffer(7): painted, .buffer(8): .buffer(try device.buffer(copying: tables.stops.span, label: "VectorStatedStops")),
            .buffer(9): .buffer(try device.buffer(copying: tables.meshPoints.span, label: "VectorStatedMeshPoints")), .buffer(10): .buffer(buffers.meshHulls), .buffer(11): .buffer(buffers.stops),
            .buffer(12): .buffer(buffers.meshPoints)
        ]
        let colors = tables.stops.isEmpty && tables.meshPoints.isEmpty ? nil : try await library.pipeline(for: ComputeRequest("vector_paint_colors"))
        let mixed: [Pass] =
            colors.map { pipeline in
                let start = Pass(pipeline: pipeline, bindings: mixing, grid: .threads(MTLSize(width: paints.count, height: 1, depth: 1)))
                return [start]
                    + paints.indices.flatMap { index in
                        (0..<vector_ramp_continuations(paints[index])).map { part in
                            let origin = SIMD3<UInt32>(UInt32(index), part + 1, 0)
                            let bindings = mixing.merging([.buffer(Int(grid_origin_slot)): .value(origin)]) { _, position in position }
                            return Pass(pipeline: pipeline, bindings: bindings, grid: .threads(MTLSize(width: 1, height: 1, depth: 1)))
                        }
                    }
            } ?? []
        let rounds = vector_dense_rounds(outlines.totals)
        let covering = rounds == 0 ? nil : try await library.pipeline(for: ComputeRequest("vector_dense_areas"))
        let cursors = placements.lazy.map { vector_mask_scratch(view, $0) }.max() ?? 0
        let checkpoints = Pass.Transient(bytes: max(texels * Int(outlines.totals.checkpoints) * footprint, cursors, MemoryLayout<Int32>.stride), label: "VectorCoverageChunks")
        let covered: [Pass] =
            covering.map { pipeline in
                (0..<rounds).map { round in
                    let request = vector_dense_at(outlines.totals, scene.arrangement.storage.tiles + 1, round)
                    let work = vector_dense_grid(view, outlines.totals, request)
                    return Pass(
                        pipeline: pipeline,
                        bindings: [
                            .buffer(0): .buffer(buffers.view), .buffer(1): .buffer(buffers.shapes), .buffer(2): .buffer(outlines.placements), .buffer(3): .buffer(outlines.tiles),
                            .buffer(4): .buffer(outlines.segments), .buffer(5): .buffer(outlines.dense), .buffer(6): .buffer(buffers.areas), .buffer(7): .transient(checkpoints),
                            .buffer(8): .value(request)
                        ], grid: .threads(MTLSize(width: Int(work.x), height: Int(work.y), depth: Int(work.z))))
                }
            } ?? []
        func layers(_ stage: any MTLComputePipelineState, shading: Bool) -> [Pass] {
            let common: [Pass.Binding: Pass.Argument] = [
                .buffer(0): .buffer(buffers.view), .buffer(1): .buffer(buffers.shapes), .buffer(2): .buffer(buffers.placements), .buffer(3): .buffer(outlines.tiles),
                .buffer(7): shading ? .buffer(buffers.paints) : painted, .buffer(9): .buffer(buffers.meshPoints), .buffer(10): .buffer(buffers.meshHulls), .buffer(11): .buffer(buffers.areas)
            ]
            let clipped: [Pass.Binding: Pass.Argument] = [.buffer(4): .buffer(outlines.segments), .buffer(5): .transient(checkpoints), .buffer(8): .buffer(buffers.stops)]
            let inputs = shading ? common : common.merging(clipped) { first, _ in first }
            return placements.indices.flatMap { index in
                let placement = placements[index]
                return (0..<vector_layer_passes(view, placement, shading)).map { step in
                    let request = vector_layer_at(view, placement, shading, UInt32(index), step)
                    let extent = MTLSize(width: Int(request.extent.x), height: Int(request.extent.y), depth: 1)
                    let bindings = inputs.merging([.buffer(6): .value(request)]) { _, value in value }
                    return Pass(pipeline: stage, bindings: bindings, grid: .threads(extent))
                }
            }
        }
        let shaded = placements.contains { $0.mesh.rounds > 0 } ? layers(try await library.pipeline(for: ComputeRequest("vector_mesh_colors")), shading: true) : []
        let clipped = placements.contains { $0.masks.rounds > 0 } ? layers(try await library.pipeline(for: ComputeRequest("vector_layer_masks")), shading: false) : []
        let prepared = mixed + covered + shaded + clipped
        let passes: [Pass] =
            prepared + [
                Pass(pipeline: crossing, bindings: shared, grid: .cooperative(MTLSize(width: Int(grid.y), height: 1, depth: 1), simdgroups: 1)),
                Pass(
                    pipeline: pipeline, bindings: shared.merging(tiled) { first, _ in first },
                    grid: .cooperative(MTLSize(width: 1 + (Int(grid.x) - 1) / pipeline.threadExecutionWidth, height: Int(grid.y), depth: 1), simdgroups: 1))
            ]
        let submission = try await ring.submit(label: "VectorTileBins") { graph throws(RenderingError) in try graph.encode(passes) }
        _ = try await ring.awaitCompletion(submission)
        return buffers
    }
}
