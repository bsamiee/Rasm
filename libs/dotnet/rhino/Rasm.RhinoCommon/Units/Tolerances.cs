using Rhino;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Units;

// --- [TYPES] ---------------------------------------------------------------------------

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
        => IO.lift(() => space.IfNone(Space.Model).Read(doc).Map(static held => held.Tolerances)).OnMainThread;

    public Fin<Tolerances> Scaled(double factor) => Validated(Absolute * factor, Relative, Angle);

    internal double AccuracyAt(double length) => double.Min(Absolute, length * Relative);

    public bool Matches(Plane left, Plane right) {
        return Orthonormal(left) && Orthonormal(right) && left.Origin.DistanceTo(right.Origin) <= Absolute
            && Aligned(left.XAxis, right.XAxis) && Aligned(left.YAxis, right.YAxis);

        static bool Orthonormal(Plane plane)
            => plane.Origin.IsValid && plane.XAxis.IsUnitVector && plane.YAxis.IsUnitVector && plane.ZAxis.IsUnitVector
                && double.Abs(plane.XAxis * plane.YAxis) <= RhinoMath.SqrtEpsilon
                && (Vector3d.CrossProduct(plane.XAxis, plane.YAxis) - plane.ZAxis).Length <= RhinoMath.SqrtEpsilon;

        bool Aligned(Vector3d first, Vector3d second) => double.Atan2(Vector3d.CrossProduct(first, second).Length, first * second) <= Angle;
    }
}

[SmartEnum]
public sealed partial class Quality {
    public static readonly Quality Final = new();
    public static readonly Quality Draft = new();
}

public sealed record Conditions(Tolerances Tolerances) {
    public Quality Quality { get; init; } = Quality.Final;

    public Option<IProgress<double>> Progress { get; init; }

    public static implicit operator Conditions(Tolerances tolerances) => new(tolerances);
}
