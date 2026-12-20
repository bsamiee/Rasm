using System.Numerics;

namespace Rasm.Geometry.Statics;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<double>]
[ValidationError<GeometryReason>]
public sealed partial class ThrustBand {
    public static readonly ThrustBand MiddleThird = Create(1d / 3d);
    public static readonly ThrustBand Ring = Create(1d);

    [MethodShape]
    public static Fin<ThrustBand> Validated(double value) => TryCreate(value, out ThrustBand? band, out GeometryReason? fault) ? band : fault;

    static partial void ValidateFactoryArguments(ref GeometryReason? validationError, ref double value) => validationError = value is > 0d and <= 1d ? null : new GeometryReason.Range<double>(value);
}

public sealed record ThrustLine {
    private readonly double _tolerance;

    internal ThrustLine(Funicular polygon, Seq<(JointThrust Joint, int Before)> crossings, int direction, double tolerance) {
        (Polygon, Joints, Thrust, _tolerance) = (polygon, crossings.Map(static crossing => crossing.Joint).Strict(), direction * polygon.Horizontal, tolerance);
        Paths = crossings.Zip(crossings.Tail, (start, end) =>
            start.Joint.At.Cons(polygon.Vertices.Skip(start.Before + 1).Take(end.Before - start.Before)).Add(end.Joint.At)).Strict();
    }

    public Funicular Polygon { get; }

    public Seq<JointThrust> Joints { get; }

    public Seq<Seq<Complex>> Paths { get; }

    public double Thrust { get; }

    public double RequiredFriction => Joints.Max(static joint => joint.RequiredFriction);

    public double Eccentricity => Joints.Bind(static joint => joint.Contacts).Max(static joint => joint.Normal switch {
        > 0d => double.Abs(joint.Eccentricity),
        _ => double.PositiveInfinity,
    });

    public double SafetyFactor => Factor(Eccentricity);

    internal static double Factor(double band) => band switch {
        > 0d => 1d / band,
        _ => double.PositiveInfinity,
    };

    public bool Contains(JointThrust joint, ThrustBand band)
        => joint.Contacts.ForAll(contact => contact.Normal > 0d && (double.Abs(contact.Eccentricity) - (double)band) * contact.HalfSpan <= _tolerance);

    public Seq<(int Joint, JointThrust Thrust)> Departures(ThrustBand band)
        => Joints.Map(static (thrust, index) => (Joint: index, Thrust: thrust))
            .Filter(row => !Contains(row.Thrust, band))
            .Strict();
}

public closed record ThrustAssessment(double SafetyFactor) {
    public sealed record Compression(ThrustLine Line, ThrustBand Band, ThrustLine Least, Option<ThrustLine> Greatest, double SafetyFactor)
        : ThrustAssessment(SafetyFactor);
    public sealed record Departure(ThrustLine Trial, double SafetyFactor) : ThrustAssessment(SafetyFactor);
}
