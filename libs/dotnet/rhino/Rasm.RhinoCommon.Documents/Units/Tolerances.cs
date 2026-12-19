using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Documents.Units;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class Tolerances {
    public double Absolute { get; }
    public double Relative { get; }
    public double Angle { get; }

    public double MeshIntersection => Absolute * Intersection.MeshIntersectionsTolerancesCoefficient;

    [MethodShape]
    public static Fin<Tolerances> Validated(double absolute, double relative, double angle)
        => TryCreate(absolute, relative, angle, out Tolerances? tolerances, out Fault<RhinoReason>? fault) ? tolerances : fault;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref double absolute, ref double relative, ref double angle)
        => validationError = (absolute, relative, angle) is ( > 0d and < double.PositiveInfinity, > 0d and < 1d, > 0d and <= double.Pi)
            ? null
            : Fault.Of(RhinoReason.OutOfRange, (absolute, relative, angle));

    public static IO<Tolerances> Read(RhinoDoc doc, Option<Space> space = default)
        => IO.lift(() => space.IfNone(Space.Model) == Space.Model
            ? Validated(doc.ModelAbsoluteTolerance, doc.ModelRelativeTolerance, doc.ModelAngleToleranceRadians)
            : Validated(doc.PageAbsoluteTolerance, doc.PageRelativeTolerance, doc.PageAngleToleranceRadians)).OnMainThread;

    public bool Matches(Plane left, Plane right)
        => left.IsValid && right.IsValid && left.Origin.DistanceTo(right.Origin) <= Absolute
        && left.XAxis.IsParallelTo(right.XAxis, Angle) is 1
        && left.YAxis.IsParallelTo(right.YAxis, Angle) is 1;
}

[SmartEnum]
public sealed partial class Fidelity {
    public static readonly Fidelity Final = new();
    public static readonly Fidelity Draft = new();
}

public sealed record Conditions(Tolerances Tolerances) {
    public Fidelity Fidelity { get; init; } = Fidelity.Final;

    public Option<IProgress<double>> Progress { get; init; }

    public static implicit operator Conditions(Tolerances tolerances) => new(tolerances);
}
