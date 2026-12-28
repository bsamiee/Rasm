using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Modeling.Solids;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ProfileExtrusion(Plane Plane, double Height) : IOperation<Seq<Curve>, Shapes<Extrusion>> {
    public bool Cap { get; init; } = true;

    public bool Nested { get; init; }

    public IO<Shapes<Extrusion>> Run(Conditions conditions, Seq<Curve> profiles)
        => Calls.OnGeometry([.. profiles], (Nested, profiles) switch {
            (false, _) => Shapes<Extrusion>.Converted(profiles, profile => Extrusion.Create(profile, Plane, Height, Cap), minimum: 0),
            (true, []) => IO.fail<Shapes<Extrusion>>(Fault.Of(RhinoReason.Mismatched, (nameof(Nested), profiles.Count))),
            (true, _) =>
                (from made in use(static () => new Extrusion())
                 from pathed in Calls.Accepted(() => made.SetPathAndUp(Plane.PointAt(0d, 0d, double.Min(Height, 0d)), Plane.PointAt(0d, 0d, double.Max(Height, 0d)), Plane.YAxis))
                 let flat = Step.Transformed<Curve>(Transform.PlaneToPlane(Plane, Plane.WorldXY))
                 from loops in profiles.Map(static (profile, index) => (Profile: profile, Index: index))
                     .FoldM(unit, (_, loop) => Profiled(made, flat, loop.Profile, loop.Index))
                 from valid in Calls.Of(() => made)
                 select new Shapes<Extrusion>(valid) { Sources = [toSeq(Range(0, profiles.Count))] }).BracketFail(),
        });

    private IO<Unit> Profiled(Extrusion made, Step<Curve> flat, Curve profile, int index)
        => Scopes.Retained(profile, EditStage.Geometry<Curve>().Apply(profile, [flat]))
            .Bind(curve => IO.lift(() => Fault.Unless(index is 0 ? made.SetOuterProfile(curve, Cap) : made.AddInnerProfile(curve), RhinoReason.Declined, nameof(Nested), index)))
            .Bracket();
}
