using System.Collections.Generic;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Solids;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class BrepCombination : IPartialOperation<Seq<Brep>, Shapes<Brep>> {
    public static readonly BrepCombination Joined = new(static (tolerances, breps) =>
        Shapes<Brep>.Mapped(() => (Brep.JoinBreps(breps, tolerances.Absolute, tolerances.Angle, out List<int[]> map), map), minimum: 1));
    public static readonly BrepCombination Appended = new(static (_, breps) => Whole(breps,
        Scopes.Transfer(static () => new Brep(), made => IO.lift(() => breps.Iter(made.Append)).Bind(_ => Calls.Of(() => made)))));
    public static readonly BrepCombination Merged = new(static (tolerances, breps) => Whole(breps, Calls.Of(() => Brep.MergeBreps(breps, tolerances.Absolute))));
    public static readonly BrepCombination Enclosed = new(static (tolerances, breps) =>
        Calls.Many(() => Brep.CreateSolid(breps, tolerances.Absolute)).Map(static solids => new Shapes<Brep>(solids)));

    [UseDelegateFromConstructor]
    internal partial IO<Shapes<Brep>> Combined(Tolerances tolerances, Seq<Brep> breps);

    public IO<Shapes<Brep>> Run(Conditions conditions, Seq<Brep> breps) => Attempt(conditions, breps).Bind(static tried => tried.Whole);

    public IO<Partial<Shapes<Brep>>> Attempt(Conditions conditions, Seq<Brep> breps)
        => Operations.Abandonable(breps, held =>
            from sorted in held.Map(static (brep, source) => (Source: source, Item: brep))
                .Apart(conditions with { Progress = None }, static brep => IO.lift(() => Calls.Validated<Brep>(brep, nameof(BrepCombination))))
            from made in sorted.Made.IsEmpty && !sorted.Refused.IsEmpty
                ? IO.pure(new Shapes<Brep>())
                : Combined(conditions.Tolerances, sorted.Made.Map(static row => row.Made).Strict())
            select new Partial<Shapes<Brep>>(
                made with { Sources = made.Sources.Map(owners => owners.Map(owner => sorted.Made[owner].Source).Strict()).Strict() }, sorted.Refused));

    private static IO<Shapes<Brep>> Whole(Seq<Brep> breps, IO<Brep> combined)
        => combined.Map(made => new Shapes<Brep>(made) { Sources = [toSeq(Range(0, breps.Count))] });
}
