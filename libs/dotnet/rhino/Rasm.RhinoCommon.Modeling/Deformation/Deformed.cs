using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;

namespace Rasm.RhinoCommon.Modeling.Deformation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Deformed<T>(Morph Morph) : GeometryEdit<T> where T : GeometryBase {
    public PieceFit Fit { get; init; }

    public override IO<Shapes<T>> Run(Conditions conditions, Seq<T> subjects) => Morph.Copies(conditions, subjects, Fit);

    public override Step<T> Stepped(Conditions conditions)
        => Step.Then<T>(copy => Morph.Prepare(conditions).Bind(prepared => prepared.Stepped<T>(Fit).Run(copy)).Bracket());

    internal override IO<Step<T>> Prepared(Conditions conditions) => Morph.Prepare(conditions).Map(prepared => prepared.Stepped<T>(Fit));
}

public sealed record Transformed<T>(Transform By) : GeometryEdit<T> where T : GeometryBase {
    public override Step<T> Stepped(Conditions conditions) => Step.Transformed<T>(By);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Transformed {
    public static IO<Shapes<T>> Copies<T>(Seq<T> subjects, params Seq<Transform> transforms) where T : GeometryBase
        => EditSequence<T>.Copies(subjects, transforms.Map(static transform => Seq(Step.Transformed<T>(transform))));

    public static Fin<(Transformed<T> Edit, Conditions Conditions)> BetweenUnits<T>(Conditions conditions, LengthUnit source, LengthUnit target) where T : GeometryBase
        => from known in Fault.Unless(!LengthUnit.IsUnset(in source) && !LengthUnit.IsUnset(in target), RhinoReason.Invalid, (source, target))
           from compatible in Fault.Unless(LengthUnit.IsNone(in source) == LengthUnit.IsNone(in target), RhinoReason.Mismatched, (source, target))
           let factor = LengthUnit.Scale(in source, in target)
           let tolerance = conditions.Tolerances
           from scaled in Tolerances.Validated(tolerance.Absolute * factor, tolerance.Relative, tolerance.Angle)
           select (new Transformed<T>(new Transform(factor)), conditions with { Tolerances = scaled });
}
