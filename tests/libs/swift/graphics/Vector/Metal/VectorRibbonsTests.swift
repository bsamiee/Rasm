internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing
internal import VectorLayout

@testable internal import Vector

// --- [FIXTURES] ------------------------------------------------------------------------

private let lines: [(from: Float, to: Float, height: Float)] = [(4, 20, 4), (8, 28, 12)]

private let long = Int(vector_ribbon_group_pieces) * Int(vector_ribbon_group_limit)

private let drawing = {
    let paths = lines.indices.map { line in vector_ribbon_path(first_joint: UInt32(2 * line), joint_count: 2, closed: 0) }
    let joints = lines.flatMap { line -> [vector_joint] in [line.from, line.to].map { x in vector_joint(position: packed_float3(x: x, y: line.height, z: 0), width: 1, values: .one) } }
    let distances = lines.flatMap { line -> [Float] in [0, line.to - line.from] }
    return VectorRibbons(
        strokes: [VectorRibbons.Stroke(width: 4, style: VectorStrokeStyle(start: .butt, end: .butt))], paints: [SIMD4(1, 0, 0, 1)],
        joined: VectorRibbons.Joined(paths: .array(paths), joints: .array(joints), distances: .array(distances)), view: vector_ribbon_view(over: SIMD2(32, 16)))
}()

private let ribbons = lines.indices.map { line -> vector_ribbon in
    let absent = UInt32(vector_shape.absent_index)
    return vector_ribbon(
        path: UInt32(line), start: vector_ribbon_end(piece: 0, share: 0, values: .one), end: vector_ribbon_end(piece: 0, share: 1, values: .one), stroke: 0, beneath: absent, paint: 0,
        beneath_paint: absent, identity: 0, lean: .zero)
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct VectorRibbonsTests {
    @Test(arguments: [false, true], [0, 9]) func aLongTailFollowsBothLegsAfterTheGroupBoundary(counted: Bool, first: Int) async throws {
        let device = try GPU.current.device
        let target = try device.output(.rgba16, 32, 16)
        let turn = first + long
        let points = (0...turn).map { index in SIMD2(Float(index - turn + 4), Float(4)) } + [SIMD2(4, 12), SIMD2(28, 12)]
        let joints = points.map { point in vector_joint(position: packed_float3(x: point.x, y: point.y, z: 0), width: 1, values: .one) }
        let distances = (0...turn).map { Float($0) } + [Float(turn + 8), Float(turn + 32)]
        let path = vector_ribbon_path(first_joint: 0, joint_count: UInt32(joints.count), closed: first == 0 ? 0 : 1)
        let style = VectorStrokeStyle(start: .butt, end: .init(cap: .butt, arrow: SIMD2(3, 2)), dashes: [Float(turn + 24), 2])
        let stroke = VectorRibbons.Stroke(width: 4, style: style)
        let scene = VectorRibbons(
            strokes: [stroke], paints: drawing.paints, joined: VectorRibbons.Joined(paths: .array([path]), joints: .array(joints), distances: .array(distances)), view: drawing.view,
            gathers: first != 0)
        var row = ribbons[0]
        row.start.piece = UInt32(first)
        row.end.piece = UInt32(turn + 1)
        let pieces = long + 2
        let slice =
            try counted
            ? VectorRibbons.Slice(ribbons: .array([row]), grid: .indirect(arguments: device.buffer([UInt32(1), 1, 1]), offset: 0), pieces: (pieces, pieces))
            : VectorRibbons.Slice(ribbons: .array([row]), grid: .threadgroups(MTLSize(width: 1, height: 1, depth: 1)), measured: { _ in (pieces, 0, nil) })
        let pass = Pass.recorded("Bend", filling: target) { graph throws(RenderingError) in try graph.encode(scene.pass([slice], into: target, load: .clear, label: "Tail", graph: &graph)) }
        _ = try await Renderer.shared(for: device).run([pass])
        let raster = try target.raster(.rgba16)
        #expect(raster[4, 9].w > 0.9)
        #expect(raster[14, 12].w > 0.9)
        #expect(raster[16, 8].w < 0.01)
    }

    @Test(arguments: [0, 1, long]) func rowsTheGPUCountsCoverWhatRowsCountedHereDo(longest: Int) async throws {
        let device = try GPU.current.device
        let counted = try device.buffer([9, UInt32(ribbons.count), 1, 1])
        let target = try device.output(.rgba16, 32, 16)
        let slice =
            switch longest {
            case 0: VectorRibbons.Slice(ribbons: .array(ribbons), grid: .threadgroups(MTLSize(width: ribbons.count, height: 1, depth: 1)))
            default: VectorRibbons.Slice(ribbons: .array(ribbons), grid: .indirect(arguments: counted, offset: MemoryLayout<UInt32>.stride), pieces: (longest: longest, total: longest + 1))
            }
        let pass = Pass.recorded("Ribbons", filling: target) { graph throws(RenderingError) in try graph.encode(drawing.pass([slice], into: target, load: .clear, label: "Ribbons", graph: &graph)) }
        _ = try await Renderer.shared(for: device).run([pass])
        let expected = Raster<SIMD4<Float16>>(width: 32, height: 16) { x, y in
            let center = SIMD2(Float(x) + 0.5, Float(y) + 0.5)
            let isCovered = lines.contains { line in abs(center.y - line.height) < 2 && (line.from..<line.to).contains(center.x) }
            return isCovered ? SIMD4(1, 0, 0, 1) : .zero
        }
        try target.raster(.rgba16).expect(matches: expected, within: 0.01)
    }
}
