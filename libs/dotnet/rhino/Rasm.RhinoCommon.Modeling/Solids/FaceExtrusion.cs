using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Solids;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record FaceExtrusion : ISingleOperation<BrepFace, Brep> {
    public sealed record Along(Curve Path) : FaceExtrusion {
        public bool Cap { get; init; } = true;

        public Option<int> Loop { get; init; }
    }

    public sealed record ToPoint(Point3d Apex) : FaceExtrusion;

    public IO<Brep> Run(Conditions conditions, BrepFace face)
        => Calls.OnGeometry(this is Along along ? [face, along.Path] : [face], (
            from alone in Scopes.Acquired(Calls.Of(() => face.DuplicateFace(duplicateMeshes: false)))
            from made in Scopes.Transfer(this switch {
                Along { Path: var path, Cap: var cap, Loop: var loop } => loop.Match(
                    Some: index =>
                        from held in IO.lift(() => face.Brep.Within(ComponentIndexType.BrepLoop, [index]))
                        from place in IO.lift(() => toSeq(face.Loops).Map(static (boundary, at) => (boundary.LoopIndex, At: at)).Find(row => row.LoopIndex == index)
                            .ToFin(Fault.Of(RhinoReason.Mismatched, (Loop: index, Face: face.FaceIndex))))
                        from swept in Calls.Of(() => alone.Faces[0].Loops[place.At].CreateExtrusion(path, cap))
                        select swept,
                    None: () => Calls.Of(() => alone.Faces[0].CreateExtrusion(path, cap))),
                ToPoint { Apex: var apex } => Calls.Of(() => alone.Faces[0].CreateExtrusionToPoint(apex)),
            }, BrepEdit.Outward)
            select made).Bracket());
}
