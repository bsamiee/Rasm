using System.Collections.Generic;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Solids;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record BrepCombination : IOperation<Seq<Brep>, Shapes<Brep>> {
    public sealed record Joined : BrepCombination;

    public sealed record Appended : BrepCombination;

    public sealed record Merged : BrepCombination;

    public sealed record Enclosed : BrepCombination;

    public IO<Shapes<Brep>> Run(Conditions conditions, Seq<Brep> breps)
        => Calls.OnGeometry([.. breps], this switch {
            Joined => Shapes<Brep>.Mapped(() => (Brep.JoinBreps(breps, conditions.Tolerances.Absolute, conditions.Tolerances.Angle, out List<int[]> map), map), minimum: 1),
            Appended or Merged => (this is Appended
                ? Scopes.Transfer(static () => new Brep(), made => IO.lift(() => breps.Iter(made.Append)).Bind(_ => Calls.Of(() => made)))
                : Calls.Of(() => Brep.MergeBreps(breps, conditions.Tolerances.Absolute)))
                .Map(made => new Shapes<Brep>(made) { Sources = [toSeq(Range(0, breps.Count))] }),
            Enclosed => Calls.Many(() => Brep.CreateSolid(breps, conditions.Tolerances.Absolute)).Map(static solids => new Shapes<Brep>(solids)),
        });
}
