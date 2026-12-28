using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Solids;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record FaceExtrusion : IOperation<BrepFace, Shapes<Brep>> {
    public sealed record Along(Curve Path) : FaceExtrusion {
        public bool Cap { get; init; } = true;

        public Option<int> Loop { get; init; }
    }

    public sealed record ToPoint(Point3d Apex) : FaceExtrusion;

    public IO<Shapes<Brep>> Run(Conditions conditions, BrepFace face)
        => Calls.OnGeometry(this is Along along ? [face, along.Path] : [face], this switch {
            Along { Path: var path, Cap: var cap, Loop: var loop } => loop.Match(
                Some: index =>
                    from held in IO.lift(() => face.Brep.Within(ComponentIndexType.BrepLoop, [index]))
                    let boundary = face.Brep.Loops[index]
                    from belongs in IO.lift(Fault.Unless(boundary.Face.FaceIndex == face.FaceIndex, RhinoReason.Mismatched, (Loop: index, Face: face.FaceIndex)))
                    from made in Calls.Of(() => boundary.CreateExtrusion(path, cap))
                    select made,
                None: () => Calls.Of(() => face.CreateExtrusion(path, cap))),
            ToPoint { Apex: var apex } => Calls.Of(() => face.CreateExtrusionToPoint(apex)),
        }).Bind(BrepEdit.Outward).Map(static made => new Shapes<Brep>(made));
}
