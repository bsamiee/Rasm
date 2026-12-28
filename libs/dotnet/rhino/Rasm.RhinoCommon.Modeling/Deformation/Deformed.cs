using System.ComponentModel.DataAnnotations;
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

public sealed record Smoothed<T>(double Factor) : GeometryEdit<T> where T : GeometryBase {
    public (bool X, bool Y, bool Z) Axes { get; init; } = (true, true, true);

    public bool FixBoundaries { get; init; } = true;

    public SmoothingCoordinateSystem CoordinateSystem { get; init; }

    public Plane Plane { get; init; } = Plane.WorldXY;

    [Range(1, int.MaxValue)] public int Iterations { get; init; } = 1;

    public Seq<int> Vertices { get; init; }

    internal override bool SelfContained => true;

    public override Step<T> Stepped(Conditions conditions)
        => Step.Then<T>(staged => IO.lift(() => Valid(staged)).Bind(_ => staged is Mesh mesh
            ? Calls.Accepted(() => Vertices.IsEmpty
                ? mesh.Smooth(Factor, Iterations, Axes.X, Axes.Y, Axes.Z, FixBoundaries, CoordinateSystem, Plane)
                : mesh.Smooth(Vertices, Factor, Iterations, Axes.X, Axes.Y, Axes.Z, FixBoundaries, CoordinateSystem, Plane)).Map(_ => staged)
            : EditStage.InPlace<T>().Apply(staged, toSeq(Range(0, Iterations)).Map(_ => Step.Then<T>(Passed)).Strict())));

    private IO<T> Passed(T staged)
        => Scopes.Transfer(Calls.Of<GeometryBase>(() => staged switch {
            Curve curve => curve.Smooth(Factor, Axes.X, Axes.Y, Axes.Z, FixBoundaries, CoordinateSystem, Plane),
            Surface surface => surface.Smooth(Factor, Axes.X, Axes.Y, Axes.Z, FixBoundaries, CoordinateSystem, Plane),
            _ => null,
        }), static made => IO.lift(Conversions.Cast<T>(made)));

    private Fin<Unit> Valid(T staged)
        => from supported in Fault.Unless(staged is Mesh || (staged is Curve or Surface && Vertices.IsEmpty), RhinoReason.Mismatched, (staged.ObjectType, Vertices.Count))
           from system in Conversions.Known(CoordinateSystem)
           from ranged in Fault.Unless(RhinoMath.IsValidDouble(Factor) && Iterations > 0, RhinoReason.OutOfRange, (Factor, Iterations))
           from frame in Fault.Unless(system is not SmoothingCoordinateSystem.CPlane || Plane.IsValid, RhinoReason.Invalid, Plane)
           from held in staged.Within(ComponentIndexType.MeshVertex, Vertices)
           select unit;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Transformed {
    public static IO<Shapes<T>> Copies<T>(Seq<T> subjects, params Seq<Transform> transforms) where T : GeometryBase
        => EditSequence<T>.Copies(subjects, transforms.Map(static transform => Seq(Step.Transformed<T>(transform))));

    public static Fin<(Transformed<T> Edit, Conditions Conditions)> BetweenUnits<T>(Conditions conditions, LengthUnit source, LengthUnit target) where T : GeometryBase
        => from known in Fault.Unless(!LengthUnit.IsUnset(in source) && !LengthUnit.IsUnset(in target), RhinoReason.Invalid, (source, target))
           from compatible in Fault.Unless(LengthUnit.IsNone(in source) == LengthUnit.IsNone(in target), RhinoReason.Mismatched, (source, target))
           let factor = LengthUnit.Scale(in source, in target)
           from scaled in conditions.Tolerances.Scaled(factor)
           select (new Transformed<T>(new Transform(factor)), conditions with { Tolerances = scaled });
}
