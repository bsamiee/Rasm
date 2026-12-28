internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

internal final class StrokePlanes: Sendable {
    internal struct Layout: Equatable, Sendable {
        internal struct Stage: Equatable, Sendable {
            let earlier: Int?
            let target: Int
            let strokes: Range<Int>
        }

        private(set) var settled: [Warp_stroke] = []
        private(set) var shown: [Warp_stroke] = []
        private(set) var place = 0

        private func held(beneath strokes: [Warp_stroke]) -> (plane: Int, count: Int)? {
            [(place, shown), (1 - place, settled)].first { _, held in !held.isEmpty && strokes.starts(with: held, by: identical) }.map { plane, held in (plane, held.count) }
        }

        func laying(_ strokes: [Warp_stroke]) -> (layout: Self, stages: [Stage]) {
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

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.place == rhs.place && lhs.settled.elementsEqual(rhs.settled, by: identical) && lhs.shown.elementsEqual(rhs.shown, by: identical)
        }
    }

    private let planes: [(offsets: any MTLTexture, frozen: any MTLTexture)]
    private let layouts = Mutex<(recorded: Layout, submitted: Layout)>((Layout(), Layout()))

    internal init(_ size: SIMD2<Int>, from allocator: ComputeEffectSession.Allocator) throws(RenderingError) {
        planes = try (0..<2).map { _ throws(RenderingError) in
            (
                try allocator.texture(width: size.x, height: size.y, pixelFormat: .rg32Float, label: "Warp.Strokes.Offsets"),
                try allocator.texture(width: size.x, height: size.y, pixelFormat: .r16Float, label: "Warp.Strokes.Frozen")
            )
        }
    }

    internal func laid(_ strokes: [Warp_stroke], over picture: SIMD2<Int>, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let isRecorded = graph.isPrepared(self)
        let (layout, stages) = layouts.withLock { layouts in isRecorded ? layouts.recorded : layouts.submitted }.laying(strokes)
        try graph.encode(
            stages.map { stage in
                let (earlier, target) = (stage.earlier.map { plane in planes[plane] }, planes[stage.target])
                return .plan(.strokes(Array(strokes[stage.strokes]), over: picture, onto: earlier?.offsets, sparing: earlier?.frozen, into: target.offsets, freezing: target.frozen))
            })
        layouts.withLock { layouts in layouts.recorded = layout }
        graph.onSubmission(of: self) { [self] in layouts.withLock { layouts in layouts.submitted = layouts.recorded } }
        return planes[layout.place].offsets
    }
}
