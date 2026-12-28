internal import CustomDump
internal import ImagingLayout
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct StrokePlanesTests {
    private enum Edit: CaseIterable {
        case begin
        case grow
        case undo
        case redraw

        func applied(to strokes: [Float], naming next: Float) -> [Float] {
            switch self {
            case .begin: strokes + [next]
            case .grow: strokes.dropLast() + [next]
            case .undo: strokes.count > 1 ? strokes.dropLast() : [next]
            case .redraw: [next] + strokes.dropFirst()
            }
        }
    }

    private static func strokes(_ names: [Float]) -> [Warp_stroke] {
        names.map { name in
            var stroke = Warp_stroke()
            stroke.radius = name
            return stroke
        }
    }

    private static func holdsItsStrokes(through edits: [Edit]) -> Bool {
        var (layout, planes, names) = (StrokePlanes.Layout(), [[Float]](repeating: [], count: 2), [Float]())
        return edits.enumerated().allSatisfy { index, edit in
            names = edit.applied(to: names, naming: Float(index + 1))
            let laid = layout.laying(strokes(names))
            laid.stages.forEach { stage in planes[stage.target] = (stage.earlier.map { plane in planes[plane] } ?? []) + names[stage.strokes] }
            layout = laid.layout
            return planes[layout.place] == names
        }
    }

    @Test func aPlaneHoldsExactlyTheStrokesOfTheMomentAfterEverySixEdits() {
        let sequences = (0..<6).reduce([[Edit]]([[]])) { sequences, _ in sequences.flatMap { sequence in Edit.allCases.map { edit in sequence + [edit] } } }
        let wrong = sequences.filter { edits in !Self.holdsItsStrokes(through: edits) }
        expectNoDifference(wrong, [])
    }

    @Test func aStrokeThatGrowsIsTheOnlyOneLaidAgain() {
        let settled = (1...40).map(Float.init)
        let begun = StrokePlanes.Layout().laying(Self.strokes(settled + [100])).layout
        let grown = begun.laying(Self.strokes(settled + [101]))
        expectNoDifference(grown.stages.map(\.strokes), [40..<41])
        expectNoDifference(grown.layout.laying(Self.strokes(settled + [102, 103])).stages.map(\.strokes), [40..<41, 41..<42])
    }
}
