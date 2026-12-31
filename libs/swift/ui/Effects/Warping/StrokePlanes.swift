internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

final class StrokePlanes: Sendable {
    struct Layout: Equatable, Sendable {
        struct Stage: Equatable, Sendable {
            let earlier: Int?
            let target: Int
            let strokes: Range<Int>
        }

        private(set) var settled: [imaging_warp_stroke] = []
        private(set) var shown: [imaging_warp_stroke] = []
        private(set) var place = 0

        func laying(_ strokes: [imaging_warp_stroke]) -> (layout: Self, stages: [Stage]) {
            let held = held(beneath: strokes)
            let (count, target) = (held?.count ?? 0, 1 - (held?.plane ?? 1))
            let last = strokes.count - 1
            return switch (strokes.count - count, held?.plane) {
            case (...0, place?): (self, [])
            case (...0, _): (Self(shown: strokes, place: 1 - target), [])
            case (1, let earlier): (Self(settled: Array(strokes[..<count]), shown: strokes, place: target), [Stage(earlier: earlier, target: target, strokes: count..<strokes.count)])
            case (_, let earlier):
                (
                    Self(settled: Array(strokes[..<last]), shown: strokes, place: 1 - target),
                    [Stage(earlier: earlier, target: target, strokes: count..<last), Stage(earlier: target, target: 1 - target, strokes: last..<strokes.count)]
                )
            }
        }

        private func held(beneath strokes: [imaging_warp_stroke]) -> (plane: Int, count: Int)? {
            let laid: [(plane: Int, strokes: [imaging_warp_stroke])] = [(place, shown), (1 - place, settled)]
            return laid.filter { _, held in !held.isEmpty && strokes.starts(with: held) }.map { plane, held in (plane: plane, count: held.count) }.max { first, next in first.count < next.count }
        }
    }

    private let planes: [(offsets: any MTLTexture, frozen: any MTLTexture)]
    private let layout = SubmittedValue(Layout())

    init(_ size: SIMD2<Int>, from allocator: ComputeEffectSession.Allocator) throws(RenderingError) {
        planes = try (0..<2).map { _ throws(RenderingError) in
            (
                try allocator.texture(width: size.x, height: size.y, pixelFormat: .rg32Float, label: "Warp.Strokes.Offsets"),
                try allocator.texture(width: size.x, height: size.y, pixelFormat: .r16Float, label: "Warp.Strokes.Frozen")
            )
        }
    }

    func laid(_ strokes: [imaging_warp_stroke], over picture: SIMD2<Int>, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let (laid, stages) = layout.value(in: graph).laying(strokes)
        try graph.encode(
            stages.map { stage in
                let (earlier, target) = (stage.earlier.map { plane in planes[plane] }, planes[stage.target])
                return .plan(.strokes(strokes[stage.strokes], over: picture, onto: earlier?.offsets, sparing: earlier?.frozen, into: target.offsets, freezing: target.frozen))
            })
        layout.keep(laid, in: &graph)
        return planes[laid.place].offsets
    }
}
